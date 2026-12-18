use crate::failure::Failure;
use crate::offline::OfflineLabelling;
use crate::protocol::{Completion, Request};
use crate::seams::SeamRepair;
use crate::segment::{Segment, Source, SpeakerProfile};

#[derive(Clone, Debug, PartialEq)]
pub enum PassEffect {
    Request(Request),
    Progress {
        labelled_samples: u64,
        total_samples: u64,
    },
    Failed {
        source: Source,
        failure: Failure,
    },
    Finished {
        segments: Vec<Segment>,
        speakers: Vec<SpeakerProfile>,
    },
}

#[derive(Debug)]
pub enum Pass {
    Labelling(OfflineLabelling),
    SeamRepair(SeamRepair),
}

impl Pass {
    pub fn begin(&mut self) -> Vec<PassEffect> {
        match self {
            Pass::Labelling(labelling) => labelling.begin(),
            Pass::SeamRepair(repair) => repair.begin(),
        }
    }

    pub fn complete(&mut self, completion: Completion) -> Vec<PassEffect> {
        match self {
            Pass::Labelling(labelling) => labelling.complete(completion),
            Pass::SeamRepair(repair) => repair.complete(completion),
        }
    }
}
