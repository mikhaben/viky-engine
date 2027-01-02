use std::str::FromStr;

use cpal::traits::{DeviceTrait, HostTrait};
use cpal::{ErrorKind, SampleFormat, SupportedStreamConfig, SupportedStreamConfigRange};
use viky_audio::{AudioFailure, DeviceId, SAMPLE_RATE_HZ};

const FORMATS: [SampleFormat; 4] = [
    SampleFormat::F32,
    SampleFormat::I16,
    SampleFormat::U16,
    SampleFormat::I32,
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InputDevice {
    pub id: DeviceId,
    pub name: String,
    pub is_default: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Selection {
    Default,
    Exact(DeviceId),
}

pub fn inputs() -> Result<Vec<InputDevice>, AudioFailure> {
    let host = cpal::default_host();
    let default = host
        .default_input_device()
        .and_then(|device| device.id().ok());
    let mut found = Vec::new();
    for device in host
        .input_devices()
        .map_err(|error| opening(&error, None))?
    {
        let described = device
            .id()
            .and_then(|id| device.description().map(|description| (id, description)));
        match described {
            Ok((id, description)) => found.push(InputDevice {
                is_default: default.as_ref() == Some(&id),
                id: DeviceId::new(id.to_string()),
                name: description.name().to_owned(),
            }),
            Err(error) if error.kind() == ErrorKind::DeviceNotAvailable => {}
            Err(error) => return Err(opening(&error, None)),
        }
    }
    Ok(found)
}

pub(crate) fn find(selection: &Selection) -> Result<(cpal::Device, DeviceId), AudioFailure> {
    let host = cpal::default_host();
    match selection {
        Selection::Default => {
            let missing = AudioFailure::DeviceMissing { device: None };
            let device = host.default_input_device().ok_or(missing)?;
            let id = device.id().map_err(|error| opening(&error, None))?;
            Ok((device, DeviceId::new(id.to_string())))
        }
        Selection::Exact(chosen) => cpal::DeviceId::from_str(chosen.as_str())
            .ok()
            .and_then(|id| host.device_by_id(&id))
            .filter(DeviceTrait::supports_input)
            .map(|device| (device, chosen.clone()))
            .ok_or_else(|| AudioFailure::DeviceMissing {
                device: Some(chosen.clone()),
            }),
    }
}

pub(crate) fn recording_format(
    device: &cpal::Device,
    id: &DeviceId,
) -> Result<SupportedStreamConfig, AudioFailure> {
    if let Ok(config) = device.default_input_config()
        && FORMATS.contains(&config.sample_format())
    {
        return Ok(config);
    }
    let offered = device
        .supported_input_configs()
        .map_err(|error| opening(&error, Some(id)))?;
    closest(offered).ok_or_else(|| AudioFailure::UnsupportedFormat {
        detail: format!("{id} offers none of {FORMATS:?}"),
    })
}

fn closest(
    offered: impl Iterator<Item = SupportedStreamConfigRange>,
) -> Option<SupportedStreamConfig> {
    offered
        .filter_map(|range| {
            let preference = FORMATS
                .iter()
                .position(|format| *format == range.sample_format())?;
            let rate = SAMPLE_RATE_HZ.clamp(range.min_sample_rate(), range.max_sample_rate());
            let rank = (rate.abs_diff(SAMPLE_RATE_HZ), range.channels(), preference);
            Some((rank, range.try_with_sample_rate(rate)?))
        })
        .min_by_key(|(rank, _)| *rank)
        .map(|(_, config)| config)
}

pub(crate) fn opening(error: &cpal::Error, device: Option<&DeviceId>) -> AudioFailure {
    match error.kind() {
        ErrorKind::PermissionDenied => AudioFailure::PermissionDenied,
        ErrorKind::DeviceNotAvailable => AudioFailure::DeviceMissing {
            device: device.cloned(),
        },
        ErrorKind::UnsupportedConfig => AudioFailure::UnsupportedFormat {
            detail: error.to_string(),
        },
        _ => AudioFailure::Backend {
            detail: error.to_string(),
        },
    }
}

pub(crate) fn recording(error: &cpal::Error, device: &DeviceId) -> Option<AudioFailure> {
    match error.kind() {
        ErrorKind::RealtimeDenied => None,
        ErrorKind::PermissionDenied => Some(AudioFailure::PermissionDenied),
        ErrorKind::DeviceNotAvailable => Some(AudioFailure::DeviceLost {
            device: device.clone(),
        }),
        ErrorKind::Xrun | ErrorKind::DeviceChanged | ErrorKind::StreamInvalidated => {
            Some(AudioFailure::Interrupted {
                detail: error.to_string(),
            })
        }
        _ => Some(AudioFailure::Backend {
            detail: error.to_string(),
        }),
    }
}

#[cfg(test)]
mod tests;
