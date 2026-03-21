use openh264::encoder::{Encoder, EncoderConfig};
use rustler::{Env, NifResult, Error, ResourceArc};
use std::sync::Mutex;

/// Wraps the OpenH264 encoder in a mutex for thread-safe NIF access.
/// Stored as a Rustler ResourceArc so Elixir holds an opaque reference
/// and Rust owns the memory.
pub struct EncoderResource {
    encoder: Mutex<Encoder>,
    width: u32,
    height: u32,
}

pub fn load(env: Env) {
    rustler::resource!(EncoderResource, env);
}

/// Create a new H.264 encoder context.
/// Returns a ResourceArc that Elixir holds as an opaque reference.
#[rustler::nif]
fn new_encoder(width: u32, height: u32, bitrate: u32) -> NifResult<(rustler::Atom, ResourceArc<EncoderResource>)> {
    let config = EncoderConfig::new(width, height)
        .max_frame_rate(30.0)
        .rate_mode(openh264::encoder::RateControlMode::Bitrate)
        .target_bitrate(bitrate);

    let encoder = Encoder::with_config(config).map_err(|e| {
        Error::Term(Box::new(format!("Failed to create encoder: {}", e)))
    })?;

    let resource = ResourceArc::new(EncoderResource {
        encoder: Mutex::new(encoder),
        width,
        height,
    });

    Ok((rustler::atoms::ok(), resource))
}

/// Encode an RGBA frame to H.264 NAL units.
/// Converts RGBA → YUV 4:2:0 (I420), then encodes.
///
/// Runs on DirtyCpu scheduler — CPU-intensive encoding work.
#[rustler::nif(schedule = "DirtyCpu")]
fn encode_frame(resource: ResourceArc<EncoderResource>, rgba: Vec<u8>) -> NifResult<(rustler::Atom, Vec<Vec<u8>>)> {
    let width = resource.width as usize;
    let height = resource.height as usize;
    let expected_len = width * height * 4;

    if rgba.len() != expected_len {
        return Err(Error::Term(Box::new(format!(
            "Expected {} bytes, got {}",
            expected_len,
            rgba.len()
        ))));
    }

    // Convert RGBA to YUV I420
    let y_size = width * height;
    let uv_size = y_size / 4;
    let mut yuv = vec![0u8; y_size + uv_size * 2];

    let (y_plane, uv_planes) = yuv.split_at_mut(y_size);
    let (u_plane, v_plane) = uv_planes.split_at_mut(uv_size);

    // Y plane: full resolution
    for i in 0..y_size {
        let r = rgba[i * 4] as f32;
        let g = rgba[i * 4 + 1] as f32;
        let b = rgba[i * 4 + 2] as f32;
        y_plane[i] = (0.299 * r + 0.587 * g + 0.114 * b).clamp(0.0, 255.0) as u8;
    }

    // U and V planes: half resolution in both dimensions
    for j in (0..height).step_by(2) {
        for i in (0..width).step_by(2) {
            let idx = j * width + i;
            let r = rgba[idx * 4] as f32;
            let g = rgba[idx * 4 + 1] as f32;
            let b = rgba[idx * 4 + 2] as f32;

            let uv_idx = (j / 2) * (width / 2) + (i / 2);
            u_plane[uv_idx] = (-0.169 * r - 0.331 * g + 0.500 * b + 128.0).clamp(0.0, 255.0) as u8;
            v_plane[uv_idx] = (0.500 * r - 0.419 * g - 0.081 * b + 128.0).clamp(0.0, 255.0) as u8;
        }
    }

    // Encode
    let mut encoder = resource.encoder.lock().map_err(|e| {
        Error::Term(Box::new(format!("Encoder lock poisoned: {}", e)))
    })?;

    let yuv_source = openh264::formats::YUVBuffer::with_strides(
        openh264::formats::YUVSource::dimensions_i32(&(width as i32, height as i32)),
        &yuv[..y_size],
        width,
        &yuv[y_size..y_size + uv_size],
        width / 2,
        &yuv[y_size + uv_size..],
        width / 2,
    );

    let bitstream = encoder.encode(&yuv_source).map_err(|e| {
        Error::Term(Box::new(format!("Encode failed: {}", e)))
    })?;

    // Extract NAL units
    let mut nals = Vec::new();
    for layer_idx in 0..bitstream.num_layers() {
        if let Some(layer) = bitstream.layer(layer_idx) {
            // Each layer contains one or more NAL units
            nals.push(layer.to_vec());
        }
    }

    Ok((rustler::atoms::ok(), nals))
}
