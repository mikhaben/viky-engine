use crate::cloud::CredentialHeader;
use crate::failure::{Failure, code};
use crate::join::JoinStyle;
use crate::json::Json;
use crate::redact::redact_message;
use crate::transcript::{Completion, Transcript, TranscriptState};

const REALTIME_URL: &str = "wss://api.openai.com/v1/realtime?intent=transcription";
const REALTIME_SAMPLE_RATE: f64 = 24_000.0;
const EMPTY_COMMIT: &str = "input_audio_buffer_commit_empty";
const LIVE_TRANSCRIBE: &str = "gpt-live-transcribe";
const REALTIME_WHISPER: &str = "gpt-realtime-whisper";

#[derive(Debug, Clone, PartialEq)]
pub enum RealtimeEffect {
    Open {
        url: &'static str,
        credential: CredentialHeader,
        sample_rate: f64,
    },
    SendText(String),
    StartAudio,
    Update(Transcript),
    Close,
    Finish(Completion),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RealtimeTakeOptions {
    pub model: String,
    pub language: Option<String>,
    pub credential_available: bool,
    pub join: JoinStyle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Handshake,
    Streaming,
    EndingTurnDetection,
    AwaitingCommit,
    Draining,
    Finished,
}

#[derive(Debug, PartialEq, Eq)]
enum Place {
    First,
    After(String),
}

#[derive(Debug, Default)]
struct Item {
    id: Option<String>,
    place: Option<Place>,
    is_placed: bool,
    predates_client_commit: bool,
    stopped_by_vad: bool,
    committed: bool,
    committed_by_unknown_side: bool,
    partial: String,
    transcript: Option<String>,
}

impl Item {
    fn has_ambiguous_commit(&self) -> bool {
        self.committed_by_unknown_side && !self.stopped_by_vad
    }

    fn was_never_committed(&self, detects_turns: bool) -> bool {
        let shows_automatic_commit =
            detects_turns && (self.stopped_by_vad || !self.partial.is_empty());
        !self.committed && self.transcript.is_none() && !shows_automatic_commit
    }

    fn follows(&self, other: &Item) -> bool {
        match (&self.place, &other.id) {
            (Some(Place::After(previous)), Some(id)) => previous == id,
            _ => false,
        }
    }
}

#[derive(Debug)]
pub struct RealtimeTake {
    phase: Phase,
    join: JoinStyle,
    events_sent: u64,
    items: Vec<Item>,
    locked_items: usize,
    locked: String,
    detects_turns: bool,
}

impl RealtimeTake {
    pub fn start(options: RealtimeTakeOptions) -> Result<(Self, Vec<RealtimeEffect>), Failure> {
        if !options.credential_available {
            return Err(Failure::new(
                code::MISSING_API_KEY,
                "OpenAI realtime STT API key is empty",
            ));
        }
        if options.model.is_empty() {
            return Err(Failure::new(
                code::MISSING_MODEL,
                "OpenAI realtime STT model is empty",
            ));
        }
        let mut take = Self {
            phase: Phase::Handshake,
            join: options.join,
            events_sent: 0,
            items: Vec::new(),
            locked_items: 0,
            locked: String::new(),
            detects_turns: detects_turns(&options.model),
        };
        let session = session_settings(&options.model, options.language.as_deref());
        let update = take.event("session.update", vec![("session", session)]);
        let open = RealtimeEffect::Open {
            url: REALTIME_URL,
            credential: CredentialHeader::AuthorizationBearer,
            sample_rate: REALTIME_SAMPLE_RATE,
        };
        Ok((take, vec![open, update]))
    }

    pub fn append_pcm16(&mut self, audio: &[u8]) -> Result<Vec<RealtimeEffect>, Failure> {
        if self.phase == Phase::Finished || audio.is_empty() {
            return Ok(Vec::new());
        }
        self.require_streaming()?;
        let audio = Json::Text(base64(audio));
        Ok(vec![self.event(
            "input_audio_buffer.append",
            vec![("audio", audio)],
        )])
    }

    pub fn end_audio(&mut self) -> Result<Vec<RealtimeEffect>, Failure> {
        if self.phase == Phase::Finished {
            return Ok(Vec::new());
        }
        self.require_streaming()?;
        if !self.detects_turns {
            return Ok(vec![self.commit()]);
        }
        self.phase = Phase::EndingTurnDetection;
        let session = turn_detection_off();
        Ok(vec![
            self.event("session.update", vec![("session", session)]),
        ])
    }

    pub fn on_text_frame(&mut self, frame: &str) -> Vec<RealtimeEffect> {
        let mut effects = Vec::new();
        let handled = match self.phase {
            Phase::Finished => Ok(()),
            Phase::Handshake => self.on_handshake_frame(frame, &mut effects),
            Phase::Streaming
            | Phase::EndingTurnDetection
            | Phase::AwaitingCommit
            | Phase::Draining => self.on_event(frame, &mut effects),
        };
        if let Err(failure) = handled.and_then(|()| self.require_proven_ending()) {
            self.finish(Completion::Failed(failure), &mut effects);
        } else if self.phase == Phase::Draining && self.locked_items == self.items.len() {
            let settled = transcript(self.locked.clone(), TranscriptState::Final);
            self.finish(Completion::Transcribed(settled), &mut effects);
        }
        effects
    }

    pub fn on_transport_failure(&mut self, detail: &str) -> Vec<RealtimeEffect> {
        let mut effects = Vec::new();
        if self.phase != Phase::Finished {
            let failure = self
                .failure("OpenAI realtime STT transport failed")
                .with_underlying(Some(redact_message(detail)));
            self.finish(Completion::Failed(failure), &mut effects);
        }
        effects
    }

    pub fn cancel(&mut self) -> Vec<RealtimeEffect> {
        let mut effects = Vec::new();
        if self.phase != Phase::Finished {
            self.finish(Completion::Cancelled, &mut effects);
        }
        effects
    }

    fn on_handshake_frame(
        &mut self,
        frame: &str,
        effects: &mut Vec<RealtimeEffect>,
    ) -> Result<(), Failure> {
        let event = self.parse(frame)?;
        match event.get("type").and_then(Json::as_str) {
            None => Err(self.failure("OpenAI realtime STT handshake event lacked a type")),
            Some("session.updated" | "transcription_session.updated") => {
                self.phase = Phase::Streaming;
                effects.push(RealtimeEffect::StartAudio);
                Ok(())
            }
            Some("error") => {
                let reason = event
                    .get("error")
                    .and_then(|error| error.get("message"))
                    .and_then(Json::as_str)
                    .unwrap_or("provider reported an error");
                Err(self.failure(&format!(
                    "OpenAI realtime STT handshake failed: {}",
                    redact_message(reason)
                )))
            }
            Some(_) => Ok(()),
        }
    }

    fn on_event(&mut self, frame: &str, effects: &mut Vec<RealtimeEffect>) -> Result<(), Failure> {
        let event = self.parse(frame)?;
        let id = event.get("item_id").and_then(Json::as_str);
        match event.get("type").and_then(Json::as_str) {
            Some("input_audio_buffer.speech_started") => self.open_item(id),
            Some("input_audio_buffer.speech_stopped") => self.item(id).stopped_by_vad = true,
            Some("input_audio_buffer.committed") => {
                self.on_committed(id, event.get("previous_item_id"), effects)?;
            }
            Some("session.updated" | "transcription_session.updated")
                if self.phase == Phase::EndingTurnDetection =>
            {
                if reported_turn_detection(&event) != Some(&Json::Null) {
                    return Err(self.failure(
                        "OpenAI realtime STT did not confirm that turn detection is off",
                    ));
                }
                effects.push(self.commit());
            }
            Some("conversation.item.input_audio_transcription.delta") => {
                let delta = self.text_field(&event, "delta")?;
                if !self.is_locked(id) {
                    self.item(id).partial.push_str(delta);
                    self.push_preview(effects);
                }
            }
            Some("conversation.item.input_audio_transcription.completed") => {
                let transcript = self.text_field(&event, "transcript")?;
                if !self.is_locked(id) {
                    self.item(id).transcript = Some(transcript.trim().to_owned());
                    if !self.lock_settled(effects) {
                        self.push_preview(effects);
                    }
                }
            }
            Some("conversation.item.input_audio_transcription.failed") => {
                return Err(
                    self.failure("OpenAI realtime STT could not transcribe part of the take")
                );
            }
            Some("error") => {
                self.on_provider_error(&event)?;
                self.lock_settled(effects);
            }
            _ => {}
        }
        Ok(())
    }

    fn commit(&mut self) -> RealtimeEffect {
        for item in &mut self.items {
            item.predates_client_commit = true;
            item.committed |= item.transcript.is_some();
        }
        self.phase = Phase::AwaitingCommit;
        self.event("input_audio_buffer.commit", Vec::new())
    }

    fn on_committed(
        &mut self,
        id: Option<&str>,
        previous: Option<&Json>,
        effects: &mut Vec<RealtimeEffect>,
    ) -> Result<(), Failure> {
        let is_awaited = self.phase == Phase::AwaitingCommit;
        let detects_turns = self.detects_turns;
        let index = self.index_of(id);
        let item = &mut self.items[index];
        item.is_placed = true;
        let is_repeated = std::mem::replace(&mut item.committed, true);
        let could_be_ours = is_awaited && !is_repeated && !item.stopped_by_vad;
        let could_be_automatic = detects_turns && item.predates_client_commit;
        item.committed_by_unknown_side |= could_be_ours && could_be_automatic;
        let is_consistent = previous.is_none_or(|previous| {
            let place = previous
                .as_str()
                .map_or(Place::First, |id| Place::After(id.to_owned()));
            self.settle_place(index, place)
        });
        if !is_consistent {
            return Err(self.failure("OpenAI realtime STT reported conflicting speech orders"));
        }
        if could_be_ours && !could_be_automatic {
            self.phase = Phase::Draining;
            let predecessor = self.position(previous.and_then(Json::as_str));
            let is_start_placed =
                predecessor.is_none_or(|known| self.items[self.chain_start(known)].is_placed);
            if is_start_placed && !detects_turns {
                self.drop_never_committed(0);
            } else if is_start_placed && previous.is_some() {
                self.drop_never_committed(predecessor.map_or(0, |known| known + 1));
            }
        }
        self.lock_settled(effects);
        Ok(())
    }

    fn drop_never_committed(&mut self, from: usize) {
        let detects_turns = self.detects_turns;
        let candidates = self.items.split_off(from);
        self.items.extend(
            candidates
                .into_iter()
                .filter(|item| !item.was_never_committed(detects_turns)),
        );
    }

    fn require_proven_ending(&self) -> Result<(), Failure> {
        let unlocked = self.unlocked_items();
        let is_owed_a_transcript = unlocked
            .iter()
            .any(|item| item.transcript.is_none() && !item.was_never_committed(self.detects_turns));
        let is_complete = unlocked.is_empty() || self.lacks_only_the_first_commit();
        let is_owed_a_commit = self.unplaced().any(|index| self.is_predecessor(index));
        match self.phase {
            Phase::AwaitingCommit
                if is_complete && self.items.iter().any(Item::has_ambiguous_commit) =>
            {
                Err(self.failure(
                    "OpenAI realtime STT did not show which side committed the last speech",
                ))
            }
            Phase::Draining
                if !unlocked.is_empty() && !is_owed_a_transcript && !is_owed_a_commit =>
            {
                Err(self.failure("OpenAI realtime STT never committed speech it had heard"))
            }
            _ => Ok(()),
        }
    }

    fn on_provider_error(&mut self, event: &Json) -> Result<(), Failure> {
        let reported = event
            .get("error")
            .and_then(|error| error.get("code"))
            .and_then(Json::as_str);
        let has_sent_commit = matches!(self.phase, Phase::AwaitingCommit | Phase::Draining);
        if reported != Some(EMPTY_COMMIT) || !has_sent_commit {
            return Err(self.failure("OpenAI realtime STT provider reported an error"));
        }
        self.phase = Phase::Draining;
        Ok(())
    }

    fn unlocked_items(&self) -> &[Item] {
        &self.items[self.locked_items..]
    }

    fn is_locked(&self, id: Option<&str>) -> bool {
        id.is_some()
            && self.items[..self.locked_items]
                .iter()
                .any(|item| item.id.as_deref() == id)
    }

    fn position(&self, id: Option<&str>) -> Option<usize> {
        id.and_then(|id| {
            self.items
                .iter()
                .position(|item| item.id.as_deref() == Some(id))
        })
    }

    fn settle_place(&mut self, index: usize, place: Place) -> bool {
        if let Some(settled) = &self.items[index].place {
            return *settled == place;
        }
        let is_placed = match &place {
            Place::First => self.move_first(index),
            Place::After(previous) => match self.position(Some(previous)) {
                Some(predecessor) => {
                    self.items[predecessor].committed = true;
                    self.move_after(predecessor, index)
                }
                None => return self.insert_predecessor(previous.clone(), index),
            },
        };
        if let Some(moved) = is_placed {
            self.items[moved].place = Some(place);
        }
        is_placed.is_some()
    }

    fn insert_predecessor(&mut self, previous: String, index: usize) -> bool {
        if index < self.locked_items {
            return false;
        }
        self.items[index].place = Some(Place::After(previous.clone()));
        let predecessor = Item {
            id: Some(previous),
            committed: true,
            ..Item::default()
        };
        self.items.insert(index, predecessor);
        true
    }

    fn move_first(&mut self, index: usize) -> Option<usize> {
        if index == 0 {
            return Some(0);
        }
        if self.locked_items > 0 || self.items[0].place == Some(Place::First) {
            return None;
        }
        let end = self.chain_end(index);
        self.items[..end].rotate_right(end - index);
        Some(0)
    }

    fn move_after(&mut self, predecessor: usize, index: usize) -> Option<usize> {
        let target = predecessor + 1;
        if target == index {
            return Some(index);
        }
        let end = self.chain_end(index);
        let is_taken = self.is_predecessor(predecessor);
        let is_circular = (index..end).contains(&predecessor);
        if is_taken || is_circular || index.min(target) < self.locked_items {
            return None;
        }
        if target < index {
            self.items[target..end].rotate_right(end - index);
            Some(target)
        } else {
            self.items[index..target].rotate_left(end - index);
            Some(target - (end - index))
        }
    }

    fn unplaced(&self) -> impl Iterator<Item = usize> {
        (self.locked_items..self.items.len()).filter(move |&index| !self.items[index].is_placed)
    }

    fn is_predecessor(&self, index: usize) -> bool {
        self.items
            .get(index + 1)
            .is_some_and(|next| next.follows(&self.items[index]))
    }

    fn lacks_only_the_first_commit(&self) -> bool {
        self.unplaced().count() == 1
            && self.unplaced().all(|index| self.is_predecessor(index))
            && self
                .unlocked_items()
                .iter()
                .all(|item| item.transcript.is_some())
    }

    fn chain_start(&self, end: usize) -> usize {
        let linked = (1..=end)
            .rev()
            .take_while(|&index| self.is_predecessor(index - 1))
            .count();
        end - linked
    }

    fn chain_end(&self, start: usize) -> usize {
        let linked = self.items[start..]
            .windows(2)
            .take_while(|pair| pair[1].follows(&pair[0]))
            .count();
        start + linked + 1
    }

    fn open_item(&mut self, id: Option<&str>) {
        if id.is_some() {
            self.item(id).predates_client_commit = true;
        } else if self.unlocked_items().iter().all(|item| item.id.is_some()) {
            self.items.push(Item {
                predates_client_commit: true,
                ..Item::default()
            });
        }
    }

    fn item(&mut self, id: Option<&str>) -> &mut Item {
        let index = self.index_of(id);
        &mut self.items[index]
    }

    fn index_of(&mut self, id: Option<&str>) -> usize {
        let mut unlocked = self.locked_items..self.items.len();
        let known = match id {
            Some(_) => self
                .position(id)
                .or_else(|| unlocked.find(|&index| self.items[index].id.is_none())),
            None => unlocked.next_back(),
        };
        let index = known.unwrap_or(self.items.len());
        if known.is_none() {
            self.items.push(Item::default());
        }
        if let Some(id) = id {
            self.items[index].id = Some(id.to_owned());
        }
        index
    }

    fn push_preview(&self, effects: &mut Vec<RealtimeEffect>) {
        let tentative = self.unlocked_items().iter().map(|item| {
            item.transcript
                .as_deref()
                .unwrap_or_else(|| item.partial.trim())
        });
        let text = self
            .join
            .join(std::iter::once(self.locked.as_str()).chain(tentative));
        let preview = transcript(text, TranscriptState::Preview);
        effects.push(RealtimeEffect::Update(preview));
    }

    fn lock_settled(&mut self, effects: &mut Vec<RealtimeEffect>) -> bool {
        let already_locked = self.locked_items;
        let is_order_final = self.phase == Phase::Draining && self.lacks_only_the_first_commit();
        let settled = self.items[already_locked..]
            .iter()
            .take_while(|item| item.is_placed || is_order_final)
            .map_while(|item| item.transcript.as_deref());
        for transcript in settled {
            self.join.append(&mut self.locked, transcript);
            self.locked_items += 1;
        }
        let has_locked = self.locked_items > already_locked;
        if has_locked {
            let locked = transcript(self.locked.clone(), TranscriptState::Locked);
            effects.push(RealtimeEffect::Update(locked));
        }
        has_locked
    }

    fn parse(&self, frame: &str) -> Result<Json, Failure> {
        Json::parse(frame.as_bytes())
            .filter(|event| matches!(event, Json::Object(_)))
            .ok_or_else(|| self.failure("OpenAI realtime STT provider sent malformed JSON"))
    }

    fn text_field<'event>(&self, event: &'event Json, name: &str) -> Result<&'event str, Failure> {
        event
            .get(name)
            .and_then(Json::as_str)
            .ok_or_else(|| self.failure(&format!("OpenAI realtime STT event lacked field={name}")))
    }

    fn require_streaming(&self) -> Result<(), Failure> {
        if self.phase == Phase::Streaming {
            return Ok(());
        }
        Err(self.failure("audio was supplied outside the open realtime input"))
    }

    fn failure(&self, message: &str) -> Failure {
        let code = match self.phase {
            Phase::Handshake => code::REALTIME_HANDSHAKE_FAILED,
            Phase::Streaming
            | Phase::EndingTurnDetection
            | Phase::AwaitingCommit
            | Phase::Draining
            | Phase::Finished => code::REALTIME_FAILED,
        };
        Failure::new(code, message)
    }

    fn event(&mut self, kind: &str, fields: Vec<(&str, Json)>) -> RealtimeEffect {
        self.events_sent += 1;
        let mut members = vec![
            ("event_id", text(&format!("viky-{}", self.events_sent))),
            ("type", text(kind)),
        ];
        members.extend(fields);
        let mut frame = String::new();
        object(members).write(&mut frame);
        RealtimeEffect::SendText(frame)
    }

    fn finish(&mut self, completion: Completion, effects: &mut Vec<RealtimeEffect>) {
        self.phase = Phase::Finished;
        effects.push(RealtimeEffect::Close);
        effects.push(RealtimeEffect::Finish(completion));
    }
}

fn transcript(text: String, state: TranscriptState) -> Transcript {
    Transcript {
        text,
        state,
        language: None,
        confidence: None,
        words: None,
        segments: None,
    }
}

fn session_settings(model: &str, language: Option<&str>) -> Json {
    let mut transcription = vec![("model", text(model))];
    if let Some(language) = language.map(text) {
        transcription.push(if is_model(model, LIVE_TRANSCRIBE) {
            ("languages", Json::Array(vec![language]))
        } else {
            ("language", language)
        });
    }
    let turn_detection = if detects_turns(model) {
        object(vec![("type", text("server_vad"))])
    } else {
        Json::Null
    };
    let input = object(vec![
        (
            "format",
            object(vec![
                ("rate", Json::Number(REALTIME_SAMPLE_RATE)),
                ("type", text("audio/pcm")),
            ]),
        ),
        (
            "noise_reduction",
            object(vec![("type", text("near_field"))]),
        ),
        ("transcription", object(transcription)),
        ("turn_detection", turn_detection),
    ]);
    object(vec![
        ("audio", object(vec![("input", input)])),
        ("type", text("transcription")),
    ])
}

fn detects_turns(model: &str) -> bool {
    !is_model(model, LIVE_TRANSCRIBE) && !is_model(model, REALTIME_WHISPER)
}

fn is_model(model: &str, family: &str) -> bool {
    model
        .strip_prefix(family)
        .is_some_and(|version| version.is_empty() || version.starts_with('-'))
}

fn turn_detection_off() -> Json {
    let input = object(vec![("turn_detection", Json::Null)]);
    object(vec![
        ("audio", object(vec![("input", input)])),
        ("type", text("transcription")),
    ])
}

fn reported_turn_detection(event: &Json) -> Option<&Json> {
    let session = event.get("session")?;
    session
        .get("audio")
        .and_then(|audio| audio.get("input"))
        .and_then(|input| input.get("turn_detection"))
        .or_else(|| session.get("turn_detection"))
}

fn text(value: &str) -> Json {
    Json::Text(value.to_owned())
}

fn object(mut members: Vec<(&str, Json)>) -> Json {
    members.sort_by_key(|(name, _)| *name);
    Json::Object(
        members
            .into_iter()
            .map(|(name, value)| (name.to_owned(), value))
            .collect(),
    )
}

fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let group = chunk
            .iter()
            .chain(std::iter::repeat(&0))
            .take(3)
            .fold(0_u32, |group, byte| group << 8 | u32::from(*byte));
        for position in 0..4 {
            if position > chunk.len() {
                out.push('=');
            } else {
                let index = group >> (18 - 6 * position) & 0x3f;
                out.push(char::from(ALPHABET[index as usize]));
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_pads_each_remainder_length() {
        assert_eq!(base64(b"Man"), "TWFu");
        assert_eq!(base64(b"Ma"), "TWE=");
        assert_eq!(base64(b"M"), "TQ==");
    }
}
