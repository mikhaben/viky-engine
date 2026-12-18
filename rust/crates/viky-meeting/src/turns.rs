#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SlotSpan {
    pub slot: usize,
    pub start_seconds: f64,
    pub end_seconds: f64,
}

impl SlotSpan {
    pub fn seconds(self) -> f64 {
        self.end_seconds - self.start_seconds
    }

    pub(crate) fn clipped(self, lower: f64, upper: f64) -> Option<Self> {
        let start_seconds = self.start_seconds.max(lower);
        let end_seconds = self.end_seconds.min(upper);
        (end_seconds > start_seconds).then_some(Self {
            slot: self.slot,
            start_seconds,
            end_seconds,
        })
    }
}

pub const MERGE_GAP_SECONDS: f64 = 0.5;
pub const MINIMUM_TURN_SECONDS: f64 = 0.3;

pub fn speaker_turns(
    runs: &[SlotSpan],
    max_turn_seconds: Option<f64>,
    seam_edges: &[f64],
) -> Vec<SlotSpan> {
    let mut ordered: Vec<SlotSpan> = runs
        .iter()
        .copied()
        .filter(|run| run.end_seconds > run.start_seconds)
        .collect();
    ordered.sort_by(|left, right| {
        left.start_seconds
            .total_cmp(&right.start_seconds)
            .then_with(|| left.end_seconds.total_cmp(&right.end_seconds))
    });

    let turns = join_same_slot(absorb_short_turns(&join_same_slot(ordered), seam_edges));
    match max_turn_seconds {
        Some(limit) if limit > 0.0 => turns
            .into_iter()
            .flat_map(|turn| cut_long_turn(turn, limit))
            .collect(),
        _ => turns,
    }
}

fn join_same_slot(turns: Vec<SlotSpan>) -> Vec<SlotSpan> {
    let mut joined: Vec<SlotSpan> = Vec::with_capacity(turns.len());
    for turn in turns {
        match joined.last_mut() {
            Some(last)
                if last.slot == turn.slot
                    && turn.start_seconds - last.end_seconds < MERGE_GAP_SECONDS =>
            {
                last.end_seconds = last.end_seconds.max(turn.end_seconds);
            }
            _ => joined.push(turn),
        }
    }
    joined
}

fn absorb_short_turns(candidates: &[SlotSpan], seam_edges: &[f64]) -> Vec<SlotSpan> {
    let mut absorbed: Vec<SlotSpan> = Vec::with_capacity(candidates.len());
    let mut carried_start: Option<f64> = None;
    for (position, candidate) in candidates.iter().enumerate() {
        let mut turn = *candidate;
        if let Some(start) = carried_start.take() {
            turn.start_seconds = start;
        }
        let touches_seam =
            seam_edges.contains(&turn.start_seconds) || seam_edges.contains(&turn.end_seconds);
        if turn.seconds() >= MINIMUM_TURN_SECONDS || touches_seam {
            absorbed.push(turn);
            continue;
        }
        match absorbed.last_mut() {
            Some(previous) if turn.start_seconds - previous.end_seconds <= MERGE_GAP_SECONDS => {
                previous.end_seconds = turn.end_seconds;
            }
            _ => {
                carried_start = candidates
                    .get(position + 1)
                    .filter(|next| next.start_seconds - turn.end_seconds <= MERGE_GAP_SECONDS)
                    .map(|_| turn.start_seconds);
            }
        }
    }
    absorbed
}

fn cut_long_turn(turn: SlotSpan, limit: f64) -> Vec<SlotSpan> {
    let mut pieces = Vec::new();
    let mut start_seconds = turn.start_seconds;
    while start_seconds < turn.end_seconds {
        let mut end_seconds = turn.end_seconds.min(start_seconds + limit);
        if turn.end_seconds - end_seconds < MINIMUM_TURN_SECONDS {
            end_seconds = turn.end_seconds;
        }
        pieces.push(SlotSpan {
            slot: turn.slot,
            start_seconds,
            end_seconds,
        });
        start_seconds = end_seconds;
    }
    pieces
}
