use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::thread;
use std::time::Duration;

use viky_stt::{
    AttemptId, AttemptOutcome, AudioFormat, CloudEffect, CloudRoute, CloudTake, CloudTakeOptions,
    Completion, Hints, HintsSnapshot, HttpResponse, LOCAL_SAMPLE_RATE, SegmentOutcome,
    SpeechEvidence, TranscriptState, WireDescriptor, code, encode_wav, is_gap_marker,
    multipart_body,
};

const BASE_PATH: &str = "/fixture/v1";
const UPLOAD_PATH: &str = "/fixture/v1/audio/transcriptions";
const BOUNDARY: &str = "viky-cloud-fixture";
const SOCKET_TIMEOUT: Duration = Duration::from_secs(5);
const RESPONSE: &[u8] = br#"{"text":" synthetic result ","language":"en"}"#;

enum Reply {
    Transcript,
    Close,
    GatewayTimeout,
}

pub(crate) fn run() -> crate::Outcome {
    run_case(Reply::Close, code::NETWORK)?;
    run_case(Reply::GatewayTimeout, "http-504")
}

fn run_case(failed_reply: Reply, failure_code: &str) -> crate::Outcome {
    let server = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
    let address = server.local_addr()?;
    let base_url = format!("http://{address}{BASE_PATH}");
    let mut descriptor = WireDescriptor::custom();
    descriptor.segment_seconds = 1.0;
    let route = CloudRoute::open_ai_compatible(descriptor, Some(&base_url), "fixture-model")?;
    let hints = HintsSnapshot::freeze(&Hints {
        language: Some("en".to_owned()),
        ..Hints::default()
    });

    let pcm = vec![0.25; LOCAL_SAMPLE_RATE as usize + 1];
    let (mut take, initial) = CloudTake::start(
        route,
        hints,
        &pcm,
        LOCAL_SAMPLE_RATE,
        CloudTakeOptions::default(),
    )?;
    let [
        CloudEffect::Encode {
            attempt: first,
            samples: first_range,
            format: AudioFormat::Wav,
        },
        CloudEffect::Encode {
            attempt: second,
            samples: second_range,
            format: AudioFormat::Wav,
        },
    ] = initial.as_slice()
    else {
        return Err("expected two planned WAV uploads".into());
    };
    if *first != (AttemptId { part: 0, number: 1 })
        || *second != (AttemptId { part: 1, number: 1 })
        || first_range.start != 0
        || first_range.end != second_range.start
        || second_range.end != pcm.len()
        || first_range.is_empty()
        || second_range.is_empty()
    {
        return Err(
            "planned uploads did not partition the fixture PCM on their first attempts".into(),
        );
    }

    let (answered, first_bytes) = upload(
        &server,
        &mut take,
        *first,
        &pcm[first_range.clone()],
        Reply::Transcript,
    )?;
    if answered != [CloudEffect::ReleasePayload { part: 0 }] {
        return Err("first upload did not release its payload and await the next part".into());
    }
    let (failed, second_bytes) = upload(
        &server,
        &mut take,
        *second,
        &pcm[second_range.clone()],
        failed_reply,
    )?;
    let [
        CloudEffect::ReleasePayload { part: 1 },
        CloudEffect::Finish(Completion::Transcribed(transcript)),
    ] = failed.as_slice()
    else {
        return Err(
            format!("{failure_code} did not settle once without scheduling a retry").into(),
        );
    };
    let Some([first_part, second_part]) = transcript.segments.as_deref() else {
        return Err("expected one successful span and one failed span".into());
    };
    if transcript.state != TranscriptState::Final
        || transcript.language.as_deref() != Some("en")
        || !transcript
            .text
            .strip_prefix("synthetic result ")
            .is_some_and(is_gap_marker)
        || first_part.index != 0
        || second_part.index != 1
        || first_part.start_seconds != 0.0
        || first_part.end_seconds != second_part.start_seconds
        || second_part.end_seconds != pcm.len() as f64 / LOCAL_SAMPLE_RATE
        || first_part.outcome
            != (SegmentOutcome::Transcribed {
                text: "synthetic result".to_owned(),
                language: Some("en".to_owned()),
            })
        || !matches!(
            &second_part.outcome,
            SegmentOutcome::Failed(failure) if failure.code == failure_code
        )
    {
        return Err("transcript did not preserve the synthetic response and missing span".into());
    }
    if !take.on_wait_elapsed(*second).is_empty() {
        return Err("a late retry timer scheduled work after the failed upload settled".into());
    }
    println!(
        "uploads=2 samples={} first_body_bytes={first_bytes} second_body_bytes={second_bytes} \
         failure={failure_code} failed_spans=1 retries=0 terminal=1",
        pcm.len()
    );
    Ok(())
}

fn upload(
    server: &TcpListener,
    take: &mut CloudTake,
    attempt: AttemptId,
    pcm: &[f32],
    reply: Reply,
) -> Result<(Vec<CloudEffect>, usize), Box<dyn std::error::Error>> {
    let wav = encode_wav(pcm, LOCAL_SAMPLE_RATE);
    let ready = take.on_encoded(attempt, Ok(wav.len() as u64));
    let [
        CloudEffect::Send {
            attempt: planned,
            request,
            ..
        },
    ] = ready.as_slice()
    else {
        return Err("encoded fixture did not produce exactly one send".into());
    };
    let address = server.local_addr()?;
    let url = request.endpoint.url();
    let target = url
        .strip_prefix(&format!("http://{address}"))
        .filter(|target| *target == UPLOAD_PATH)
        .ok_or("planned upload changed the loopback destination")?;
    if *planned != attempt || request.credential.is_some() || request.format != AudioFormat::Wav {
        return Err("planned upload changed the attempt, credentials, or format".into());
    }
    let body = multipart_body(BOUNDARY, &request.fields, request.format, &wav);
    let (result, received) = exchange(server, address, target, &body, &wav, reply)?;
    let effects = take.on_outcome(attempt, result, &SpeechEvidence::Unavailable, 0.0);
    Ok((effects, received))
}

fn exchange(
    server: &TcpListener,
    address: SocketAddr,
    target: &str,
    body: &[u8],
    wav: &[u8],
    reply: Reply,
) -> io::Result<(AttemptOutcome, usize)> {
    let mut client = TcpStream::connect_timeout(&address, SOCKET_TIMEOUT)?;
    client.set_read_timeout(Some(SOCKET_TIMEOUT))?;
    client.set_write_timeout(Some(SOCKET_TIMEOUT))?;
    let (peer, _) = server.accept()?;
    peer.set_read_timeout(Some(SOCKET_TIMEOUT))?;
    peer.set_write_timeout(Some(SOCKET_TIMEOUT))?;

    thread::scope(|scope| {
        let receipt = scope.spawn(move || receive_upload(peer, wav, reply));
        let response = (|| {
            write!(
                client,
                "POST {target} HTTP/1.1\r\nHost: {address}\r\n\
                 Content-Type: multipart/form-data; boundary={BOUNDARY}\r\n\
                 Content-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            )?;
            client.write_all(body)?;
            client.shutdown(Shutdown::Write)?;
            read_response(client)
        })();
        let received = receipt
            .join()
            .map_err(|_| io::Error::other("loopback receiver panicked"))??;
        Ok((response?, received))
    })
}

fn receive_upload(mut peer: TcpStream, wav: &[u8], reply: Reply) -> io::Result<usize> {
    let mut input = BufReader::new(&mut peer);
    let (line, headers) = read_head(&mut input)?;
    if line != format!("POST {UPLOAD_PATH} HTTP/1.1\r\n")
        || !headers
            .lines()
            .any(|line| line == format!("Content-Type: multipart/form-data; boundary={BOUNDARY}"))
        || headers.lines().any(|line| {
            let name = line.split_once(':').map_or(line, |(name, _)| name);
            name.eq_ignore_ascii_case("authorization") || name.eq_ignore_ascii_case("xi-api-key")
        })
    {
        return Err(io::Error::other("unexpected upload request headers"));
    }
    let payload = read_body(&mut input, &headers)?;
    if !input.fill_buf()?.is_empty() {
        return Err(io::Error::other(
            "unexpected bytes after the single upload body",
        ));
    }
    for part in [
        b"name=\"model\"\r\n\r\nfixture-model\r\n".as_slice(),
        b"name=\"language\"\r\n\r\nen\r\n",
        b"name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n",
        wav,
    ] {
        if !payload.windows(part.len()).any(|window| window == part) {
            return Err(io::Error::other(
                "multipart upload omitted a planned field or WAV payload",
            ));
        }
    }
    let (status, body): (&str, &[u8]) = match reply {
        Reply::Close => return Ok(payload.len()),
        Reply::Transcript => ("200 OK", RESPONSE),
        Reply::GatewayTimeout => ("504 Gateway Timeout", br#"{"error":"gateway timed out"}"#),
    };
    write!(
        peer,
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    peer.write_all(body)?;
    Ok(payload.len())
}

fn read_response(peer: TcpStream) -> io::Result<AttemptOutcome> {
    let mut input = BufReader::new(peer);
    if input.fill_buf()?.is_empty() {
        return Ok(AttemptOutcome::ConnectionLost {
            detail: "loopback closed before sending a response".to_owned(),
        });
    }
    let (line, headers) = read_head(&mut input)?;
    let Some(status) = line
        .strip_prefix("HTTP/1.1 ")
        .and_then(|line| line.split_once(' '))
        .and_then(|(status, _)| status.parse().ok())
    else {
        return Err(io::Error::other("invalid loopback HTTP response status"));
    };
    Ok(AttemptOutcome::Response(HttpResponse {
        status,
        retry_after: None,
        received_at_unix_seconds: 0.0,
        body: read_body(&mut input, &headers)?,
    }))
}

fn read_head(input: &mut impl BufRead) -> io::Result<(String, String)> {
    let mut first = String::new();
    input.read_line(&mut first)?;
    let mut headers = String::new();
    loop {
        let mut line = String::new();
        if input.read_line(&mut line)? == 0 {
            return Err(io::Error::other(
                "loopback closed before completing the HTTP headers",
            ));
        }
        if line == "\r\n" {
            return Ok((first, headers));
        }
        headers.push_str(&line);
    }
}

fn read_body(input: &mut impl Read, headers: &str) -> io::Result<Vec<u8>> {
    let length = headers
        .lines()
        .find_map(|line| line.strip_prefix("Content-Length: "))
        .and_then(|length| length.parse().ok())
        .ok_or_else(|| io::Error::other("invalid loopback HTTP Content-Length"))?;
    let mut body = vec![0; length];
    input.read_exact(&mut body)?;
    Ok(body)
}
