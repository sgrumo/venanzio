use audiopus::coder::Encoder;
use audiopus::{Application, Channels, SampleRate, Bitrate};
use rustler::{Error, NifResult, Resource, ResourceArc};
use std::sync::Mutex;

rustler::atoms! {
    ok,
}

/// Wraps the Opus encoder in a mutex for thread-safe NIF access.
pub struct OpusEncoderResource {
    encoder: Mutex<Encoder>,
    channels: u16,
    frame_size: usize,
}

#[rustler::resource_impl]
impl Resource for OpusEncoderResource {}

/// Create a new Opus encoder.
/// sample_rate: 48000 (standard for Opus)
/// channels: 1 (mono) or 2 (stereo)
#[rustler::nif]
fn new_opus_encoder(
    sample_rate: u32,
    channels: u32,
) -> NifResult<(rustler::Atom, ResourceArc<OpusEncoderResource>)> {
    let opus_channels = match channels {
        1 => Channels::Mono,
        2 => Channels::Stereo,
        _ => return Err(Error::Term(Box::new("channels must be 1 or 2"))),
    };

    let opus_rate = match sample_rate {
        48000 => SampleRate::Hz48000,
        24000 => SampleRate::Hz24000,
        16000 => SampleRate::Hz16000,
        12000 => SampleRate::Hz12000,
        8000 => SampleRate::Hz8000,
        _ => return Err(Error::Term(Box::new("unsupported sample rate"))),
    };

    let mut encoder = Encoder::new(opus_rate, opus_channels, Application::LowDelay).map_err(|e| {
        Error::Term(Box::new(format!("Failed to create Opus encoder: {}", e)))
    })?;

    // 128 kbps is good quality for stereo game audio
    encoder
        .set_bitrate(Bitrate::BitsPerSecond(128_000))
        .map_err(|e| {
            Error::Term(Box::new(format!("Failed to set bitrate: {}", e)))
        })?;

    // frame_size = 960 samples per channel at 48kHz = 20ms
    let frame_size = (sample_rate / 50) as usize;

    let resource = ResourceArc::new(OpusEncoderResource {
        encoder: Mutex::new(encoder),
        channels: channels as u16,
        frame_size,
    });

    Ok((ok(), resource))
}

/// Encode a PCM audio frame to Opus.
/// pcm_data: raw s16le PCM bytes (frame_size * channels * 2 bytes)
/// Returns compressed Opus packet.
///
/// Runs on DirtyCpu scheduler.
#[rustler::nif(schedule = "DirtyCpu")]
fn encode_audio(
    resource: ResourceArc<OpusEncoderResource>,
    pcm_data: Vec<u8>,
) -> NifResult<(rustler::Atom, Vec<u8>)> {
    let channels = resource.channels as usize;
    let frame_size = resource.frame_size;
    let expected_bytes = frame_size * channels * 2;

    if pcm_data.len() != expected_bytes {
        return Err(Error::Term(Box::new(format!(
            "Expected {} bytes, got {}",
            expected_bytes,
            pcm_data.len()
        ))));
    }

    // Convert bytes to i16 samples (little-endian)
    let samples: Vec<i16> = pcm_data
        .chunks_exact(2)
        .map(|chunk| i16::from_le_bytes([chunk[0], chunk[1]]))
        .collect();

    let mut encoder = resource.encoder.lock().map_err(|e| {
        Error::Term(Box::new(format!("Opus encoder lock poisoned: {}", e)))
    })?;

    // Max Opus packet size
    let mut output = vec![0u8; 4000];

    let encoded_len = encoder
        .encode(&samples, &mut output)
        .map_err(|e| Error::Term(Box::new(format!("Opus encode failed: {}", e))))?;

    output.truncate(encoded_len);

    Ok((ok(), output))
}
