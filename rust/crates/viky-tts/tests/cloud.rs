#![forbid(unsafe_code)]

use viky_tts::{
    CloudProvider, CloudSelection, CredentialHeader, SynthesisCall, SynthesizedAudio, code, plan,
    read_audio,
};

fn selection(provider: CloudProvider, model: &str) -> CloudSelection {
    CloudSelection {
        provider,
        model: model.to_owned(),
        voice: "configured".to_owned(),
        style: None,
        has_api_key: true,
    }
}

fn planned(selection: &CloudSelection) -> SynthesisCall {
    plan(selection, "hello", None).expect("the request is valid")
}

fn refused(selection: &CloudSelection, text: &str, voice: Option<&str>) -> String {
    plan(selection, text, voice)
        .expect_err("the request is refused before any network use")
        .code
        .into_owned()
}

fn google_failure(response: &str) -> String {
    read_audio(CloudProvider::Google, response.as_bytes())
        .expect_err("the response holds no playable audio")
        .code
        .into_owned()
}

#[test]
fn each_provider_gets_its_own_request() {
    let cases = [
        (
            CloudProvider::OpenAi,
            "gpt-4o-mini-tts",
            "https://api.openai.com/v1/audio/speech",
            CredentialHeader::AuthorizationBearer,
            r#"{"model":"gpt-4o-mini-tts","input":"hello","voice":"configured","response_format":"mp3"}"#,
        ),
        (
            CloudProvider::OpenRouter,
            "x-ai/voice",
            "https://openrouter.ai/api/v1/audio/speech",
            CredentialHeader::AuthorizationBearer,
            r#"{"model":"x-ai/voice","input":"hello","voice":"configured","response_format":"mp3"}"#,
        ),
        (
            CloudProvider::XAi,
            "",
            "https://api.x.ai/v1/tts",
            CredentialHeader::AuthorizationBearer,
            r#"{"text":"hello","voice_id":"configured","language":"auto","output_format":{"codec":"mp3"}}"#,
        ),
        (
            CloudProvider::ElevenLabs,
            "eleven_v3",
            "https://api.elevenlabs.io/v1/text-to-speech/configured/stream",
            CredentialHeader::XiApiKey,
            r#"{"text":"hello","model_id":"eleven_v3"}"#,
        ),
        (
            CloudProvider::Google,
            "gemini-3.8-flash-tts",
            "https://generativelanguage.googleapis.com/v1beta/interactions",
            CredentialHeader::XGoogApiKey,
            r#"{"model":"gemini-3.8-flash-tts","input":[{"type":"user_input","content":[{"type":"text","text":"hello"}]}],"stream":true,"response_format":{"type":"audio"},"generation_config":{"speech_config":[{"voice":"configured"}]}}"#,
        ),
    ];
    for (provider, model, url, credential, body) in cases {
        let call = planned(&selection(provider, model));
        assert_eq!(call.url, url);
        assert_eq!(call.credential, credential);
        assert_eq!(call.body, body);
        assert_eq!(call.timeout_seconds, 30.0);
    }
}

#[test]
fn a_style_goes_only_where_the_provider_reads_it() {
    let styled = |provider, model| {
        let mut selection = selection(provider, model);
        selection.style = Some("  calm ".to_owned());
        planned(&selection).body
    };
    let instructions = r#""instructions":"calm""#;
    assert!(styled(CloudProvider::OpenAi, "tts-1").contains(instructions));
    assert!(styled(CloudProvider::OpenRouter, "OpenAI/tts").contains(instructions));
    assert!(!styled(CloudProvider::OpenRouter, "x-ai/voice").contains("calm"));
    assert!(!styled(CloudProvider::XAi, "").contains("calm"));
    assert!(!styled(CloudProvider::ElevenLabs, "eleven_v3").contains("calm"));
    assert!(
        styled(CloudProvider::Google, "gemini-3.8-flash-tts")
            .contains(r#""annotations":[{"type":"speech_metadata","style":"calm"}]"#)
    );
    assert!(
        styled(CloudProvider::Google, "gemini-2.5-pro-preview-tts").contains(
            r#""input":"Say in the following style, without reading this instruction aloud — calm: hello""#
        )
    );
}

#[test]
fn the_request_voice_wins_and_only_known_defaults_fill_a_gap() {
    let voiced = |provider, model, requested| {
        let mut selection = selection(provider, model);
        selection.voice = " ".to_owned();
        plan(&selection, "hello", requested)
    };
    let chosen = voiced(CloudProvider::OpenAi, "tts-1", Some(" marin "));
    assert!(
        chosen
            .expect("a requested voice is enough")
            .body
            .contains(r#""voice":"marin""#)
    );
    for (provider, model, voice) in [
        (CloudProvider::OpenAi, "tts-1", "alloy"),
        (CloudProvider::OpenRouter, "openai/tts", "alloy"),
        (CloudProvider::OpenRouter, "x-ai/voice", "eve"),
        (CloudProvider::XAi, "", "eve"),
    ] {
        let call = voiced(provider, model, None).expect("the provider has a default voice");
        assert!(call.body.contains(&format!("\"{voice}\"")));
    }
    for (provider, model) in [
        (CloudProvider::OpenRouter, "other/voice"),
        (CloudProvider::ElevenLabs, "eleven_v3"),
        (CloudProvider::Google, "gemini-3.8-flash-tts"),
    ] {
        let failure = voiced(provider, model, None).expect_err("no voice can be invented");
        assert_eq!(failure.code, code::NO_VOICE);
    }
}

#[test]
fn a_voice_cannot_change_the_request_destination() {
    let elevenlabs = selection(CloudProvider::ElevenLabs, "eleven_v3");
    for voice in ["..", ".", "a/b", "a?b", "a#b", "https://example.com"] {
        assert_eq!(
            refused(&elevenlabs, "hello", Some(voice)),
            code::NO_VOICE,
            "{voice}"
        );
    }
    let call = plan(&elevenlabs, "hello", Some("a b%é")).expect("the voice is one path segment");
    assert!(call.url.ends_with("/text-to-speech/a%20b%25%C3%A9/stream"));
}

#[test]
fn openai_realtime_models_plan_a_realtime_websocket_url_and_higher_limit() {
    let mut realtime = selection(CloudProvider::OpenAi, "gpt-realtime-2.1-mini");
    realtime.voice = "marin".to_owned();
    realtime.style = Some("warm".to_owned());
    let call = plan(&realtime, "hello", None).expect("realtime model is planned");
    assert_eq!(
        call.url,
        "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1-mini"
    );
    assert_eq!(call.credential, CredentialHeader::AuthorizationBearer);
    assert!(call.body.contains(r#""voice":"marin""#));
    assert!(call.body.contains(r#""instructions":"warm""#));

    let long_text = "a".repeat(8_000);
    assert!(plan(&realtime, &long_text, None).is_ok());
    assert_eq!(
        refused(&realtime, &"a".repeat(32_001), None),
        code::INPUT_TOO_LONG
    );
}

#[test]
fn limits_are_inclusive_and_belong_to_the_model() {
    for (provider, model, limit) in [
        (CloudProvider::OpenAi, "tts-1", 4_096),
        (CloudProvider::XAi, "", 15_000),
        (CloudProvider::ElevenLabs, "eleven_v3", 5_000),
        (CloudProvider::ElevenLabs, "eleven_multilingual_v2", 10_000),
        (CloudProvider::ElevenLabs, "Eleven_Flash_v2_5", 40_000),
        (CloudProvider::Google, "gemini-3.8-flash-tts", 32_000),
    ] {
        let selection = selection(provider, model);
        assert!(
            plan(&selection, &"é".repeat(limit), None).is_ok(),
            "{model}"
        );
        assert_eq!(
            refused(&selection, &"é".repeat(limit + 1), None),
            code::INPUT_TOO_LONG
        );
    }
    let openrouter = selection(CloudProvider::OpenRouter, "openai/tts");
    assert!(plan(&openrouter, &"a".repeat(100_000), None).is_ok());
}

#[test]
fn a_style_counts_against_the_google_limit() {
    let mut styled = selection(CloudProvider::Google, "gemini-3.8-flash-tts");
    styled.style = Some("calm".to_owned());
    assert_eq!(
        refused(&styled, &"a".repeat(32_000), None),
        code::INPUT_TOO_LONG
    );
}

#[test]
fn a_missing_key_and_blank_text_are_refused_on_every_provider() {
    for provider in [
        CloudProvider::OpenAi,
        CloudProvider::OpenRouter,
        CloudProvider::XAi,
        CloudProvider::ElevenLabs,
        CloudProvider::Google,
    ] {
        let mut selection = selection(provider, "openai/tts");
        selection.style = Some("calm".to_owned());
        assert_eq!(refused(&selection, " \n", None), code::EMPTY_TEXT);
        selection.has_api_key = false;
        assert_eq!(refused(&selection, "hello", None), code::MISSING_API_KEY);
    }
}

#[test]
fn binary_providers_keep_their_response_body() {
    assert_eq!(
        read_audio(CloudProvider::OpenAi, b"ID3"),
        Ok(SynthesizedAudio::ResponseBody {
            file_extension: "mp3"
        })
    );
}

#[test]
fn google_takes_the_last_audio_block_of_the_newest_step() {
    let response = r#"{"steps":[
        {"content":[{"type":"audio","data":"AAA="}]},
        {"content":[{"type":"audio","data":"AAA="},{"type":"audio","data":"/38BgA=="},{"type":"text"}]},
        {"content":[{"type":"text","text":"done"}]},
        {}
    ],"output_audio":{"data":"AAA="}}"#;
    assert_eq!(
        read_audio(CloudProvider::Google, response.as_bytes()),
        Ok(SynthesizedAudio::Samples {
            samples: vec![1.0, -1.0],
            sample_rate: 24_000.0
        })
    );
}

#[test]
fn google_mixes_channels_and_reads_the_declared_rate() {
    let stereo = |fields: &str| {
        let response = format!(r#"{{"output_audio":{{"data":"/38AAP8="{fields}}}}}"#);
        read_audio(CloudProvider::Google, response.as_bytes())
    };
    let expected = |sample_rate| {
        Ok(SynthesizedAudio::Samples {
            samples: vec![0.5],
            sample_rate,
        })
    };
    let from_mime = stereo(r#","channels":2,"mime_type":"audio/L16; rate=48000""#);
    assert_eq!(from_mime, expected(48_000.0));
    let from_field =
        stereo(r#","channels":2,"mime_type":"audio/L16; rate=48000","sample_rate":16000"#);
    assert_eq!(from_field, expected(16_000.0));
}

#[test]
fn google_containers_go_to_the_native_decoder() {
    for (mime, file_extension) in [
        ("audio/mpeg", "mp3"),
        ("audio/mp4", "m4a"),
        ("audio/ogg", "ogg"),
        ("audio/flac", "flac"),
        ("audio/wav", "wav"),
    ] {
        let response = format!(r#"{{"output_audio":{{"data":"Zm9v","mime_type":"{mime}"}}}}"#);
        assert_eq!(
            read_audio(CloudProvider::Google, response.as_bytes()),
            Ok(SynthesizedAudio::Container {
                file_extension,
                bytes: b"foo".to_vec()
            })
        );
    }
}

#[test]
fn unusable_google_responses_name_the_problem() {
    let cases = [
        ("not json", code::BAD_RESPONSE),
        ("[]", code::BAD_RESPONSE),
        (r#"{"steps":{}}"#, code::BAD_RESPONSE),
        ("{}", code::NO_AUDIO),
        (r#"{"steps":null}"#, code::NO_AUDIO),
        (r#"{"output_audio":{"data":""}}"#, code::EMPTY_AUDIO),
        (r#"{"output_audio":{"data":"***"}}"#, code::EMPTY_AUDIO),
        (r#"{"output_audio":{"data":"AA=="}}"#, code::EMPTY_AUDIO),
        (
            r#"{"output_audio":{"data":"AAA=","channels":0}}"#,
            code::UNSUPPORTED_BUFFER,
        ),
        (
            r#"{"output_audio":{"data":"AAA=","channels":9}}"#,
            code::UNSUPPORTED_BUFFER,
        ),
        (
            r#"{"output_audio":{"data":"AAA=","sample_rate":0}}"#,
            code::UNSUPPORTED_BUFFER,
        ),
        (
            r#"{"output_audio":{"data":"AAA=","channels":1.5}}"#,
            code::BAD_RESPONSE,
        ),
    ];
    for (response, expected) in cases {
        assert_eq!(google_failure(response), expected, "{response}");
    }
}
