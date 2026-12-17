//! Ogg/Opus writing on Windows: the microphone's mono PCM is resampled to
//! 48 kHz, encoded by libopus (the `unsafe-libopus` transpile, so no C toolchain
//! and no DLL) and muxed by `ogg`. The file stays readable if a crash cuts it
//! short: Ogg pages flush every second.
//!
//! Only Opus is written here; AAC stays with AudioToolbox on the Mac.

use std::fs::File;
use std::path::Path;

use anyhow::{bail, Result};
use unsafe_libopus::{
    opus_encode_float, opus_encoder_create, opus_encoder_ctl, opus_encoder_destroy, OpusEncoder,
    OPUS_APPLICATION_VOIP, OPUS_GET_LOOKAHEAD_REQUEST, OPUS_SET_BITRATE_REQUEST,
};

use crate::ogg::{OggOpusMuxer, OPUS_FRAME_SAMPLES_48K};

pub const AAC_FILE_EXTENSION: &str = "aac";
pub const OPUS_BIT_RATE: u32 = 24_000;
pub const OPUS_FILE_EXTENSION: &str = "opus";

const OPUS_SAMPLE_RATE: u32 = 48_000;
const FRAME: usize = OPUS_FRAME_SAMPLES_48K as usize;
/// The largest packet libopus writes for one frame (RFC 6716 §3.2.1 allows 1275 bytes).
const MAX_PACKET: usize = 4_000;

// MARK: - Resampler

/// Input samples on each side of an output sample when the rates are close.
const HALF_TAPS: usize = 16;

/// Streaming windowed-sinc resampler for one channel. Each output sample is a
/// weighted sum of the input around its position; going down in rate the kernel
/// widens so nothing above the new Nyquist frequency folds back.
struct Resampler {
    /// Input samples per output sample.
    step: f64,
    /// Kernel cutoff relative to the input Nyquist frequency (≤ 1).
    cutoff: f64,
    half: usize,
    buffer: Vec<f32>,
    /// Where the next output sample falls, as an index into `buffer`.
    position: f64,
}

impl Resampler {
    fn new(input_rate: f64, output_rate: f64) -> Resampler {
        let cutoff = (output_rate / input_rate).min(1.0);
        let half = (HALF_TAPS as f64 / cutoff).ceil() as usize;
        // Silence before the first sample is its left context.
        Resampler { step: input_rate / output_rate, cutoff, half, buffer: vec![0.0; half], position: half as f64 }
    }

    fn process(&mut self, input: &[f32], output: &mut Vec<f32>) {
        self.buffer.extend_from_slice(input);
        let half = self.half as f64;
        loop {
            let center = self.position.floor() as usize;
            if center + self.half >= self.buffer.len() {
                break;
            }
            let mut sum = 0.0f64;
            for index in center + 1 - self.half..=center + self.half {
                let distance = index as f64 - self.position;
                let x = distance * self.cutoff * std::f64::consts::PI;
                let sinc = if x.abs() < 1e-9 { 1.0 } else { x.sin() / x };
                let window = 0.5 + 0.5 * (distance / half * std::f64::consts::PI).cos();
                sum += f64::from(self.buffer[index]) * sinc * window * self.cutoff;
            }
            output.push(sum as f32);
            self.position += self.step;
        }
        let keep_from = (self.position.floor() as usize + 1).saturating_sub(self.half);
        if keep_from > 0 {
            self.buffer.drain(..keep_from);
            self.position -= keep_from as f64;
        }
    }

    /// The samples still waiting for their right context.
    fn finish(&mut self, output: &mut Vec<f32>) {
        let tail = vec![0.0; self.half];
        self.process(&tail, output);
    }
}

// MARK: - Opus

/// Encodes mono `f32` PCM to 24 kbps Opus and muxes it into Ogg pages.
pub struct OpusWriter {
    encoder: *mut OpusEncoder,
    muxer: Option<OggOpusMuxer<File>>,
    resampler: Option<Resampler>,
    /// 48 kHz samples that do not fill a frame yet.
    pending: Vec<f32>,
    packet: Vec<u8>,
    lookahead: usize,
    frames_written: u64,
}

// SAFETY: the encoder state is owned by one writer thread at a time and never shared.
unsafe impl Send for OpusWriter {}

impl OpusWriter {
    /// `sample_rate` is the rate of the mono PCM handed to `write`.
    pub fn create(path: &Path, sample_rate: f64, channels: u32) -> Result<OpusWriter> {
        if channels != 1 {
            bail!("Opus writer takes 1 channel (mono), not {channels}");
        }
        if !(sample_rate > 0.0) {
            bail!("Opus writer needs a positive sample rate, not {sample_rate}");
        }
        let mut error = 0;
        // SAFETY: plain constructor; the result is checked before use and destroyed in `dispose`.
        let encoder = unsafe { opus_encoder_create(OPUS_SAMPLE_RATE as i32, 1, OPUS_APPLICATION_VOIP, &mut error) };
        if encoder.is_null() || error != 0 {
            bail!("could not create the Opus encoder (libopus error {error})");
        }
        let mut lookahead = 0i32;
        // SAFETY: `encoder` is live; each request gets the argument type it documents.
        let status = unsafe {
            let status = opus_encoder_ctl!(encoder, OPUS_SET_BITRATE_REQUEST, OPUS_BIT_RATE as i32);
            opus_encoder_ctl!(encoder, OPUS_GET_LOOKAHEAD_REQUEST, &mut lookahead);
            status
        };
        let dispose = || unsafe { opus_encoder_destroy(encoder) };
        if status != 0 {
            dispose();
            bail!("the Opus encoder refused {OPUS_BIT_RATE} bps (libopus error {status})");
        }
        let lookahead = lookahead.clamp(0, i32::from(u16::MAX)) as usize;

        let file = match File::create(path) {
            Ok(file) => file,
            Err(error) => {
                dispose();
                return Err(error.into());
            }
        };
        let muxer = match OggOpusMuxer::new(file, 1, lookahead as u16, sample_rate.round().max(1.0) as u32) {
            Ok(muxer) => muxer,
            Err(error) => {
                dispose();
                remove_if_empty(path);
                return Err(error);
            }
        };
        let same_rate = (sample_rate - f64::from(OPUS_SAMPLE_RATE)).abs() < 0.5;
        Ok(OpusWriter {
            encoder,
            muxer: Some(muxer),
            resampler: (!same_rate).then(|| Resampler::new(sample_rate, f64::from(OPUS_SAMPLE_RATE))),
            pending: Vec::with_capacity(FRAME * 4),
            packet: vec![0u8; MAX_PACKET],
            lookahead,
            frames_written: 0,
        })
    }

    /// Appends mono `f32` PCM samples and writes every completed Opus packet.
    pub fn write(&mut self, samples: &[f32]) -> Result<()> {
        if samples.is_empty() {
            return Ok(());
        }
        self.frames_written += samples.len() as u64;
        match &mut self.resampler {
            Some(resampler) => resampler.process(samples, &mut self.pending),
            None => self.pending.extend_from_slice(samples),
        }
        self.encode_whole_frames()
    }

    fn encode_whole_frames(&mut self) -> Result<()> {
        let mut start = 0;
        while self.pending.len() - start >= FRAME {
            // SAFETY: `pending[start..]` holds at least one frame and `packet` is `MAX_PACKET` bytes.
            let written = unsafe {
                opus_encode_float(
                    self.encoder,
                    self.pending[start..].as_ptr(),
                    FRAME as i32,
                    self.packet.as_mut_ptr(),
                    self.packet.len() as i32,
                )
            };
            start += FRAME;
            if written < 0 {
                self.pending.drain(..start);
                bail!("Opus encoding failed (libopus error {written})");
            }
            if let Some(muxer) = &mut self.muxer {
                muxer.write_packet(&self.packet[..written as usize], OPUS_FRAME_SAMPLES_48K)?;
            }
        }
        self.pending.drain(..start);
        Ok(())
    }

    pub fn frames_written(&self) -> u64 {
        self.frames_written
    }

    /// Encodes what is left (padded with silence past the encoder's lookahead,
    /// so the last words survive decoding), writes the EOS page and closes.
    pub fn finish(mut self) -> Result<u64> {
        if let Some(resampler) = &mut self.resampler {
            resampler.finish(&mut self.pending);
        }
        let padded = (self.pending.len() + self.lookahead).div_ceil(FRAME) * FRAME;
        self.pending.resize(padded, 0.0);
        self.encode_whole_frames()?;
        if let Some(muxer) = self.muxer.take() {
            muxer.finish()?;
        }
        self.dispose();
        Ok(self.frames_written)
    }

    fn dispose(&mut self) {
        if !self.encoder.is_null() {
            // SAFETY: created by `opus_encoder_create`, destroyed once.
            unsafe { opus_encoder_destroy(self.encoder) };
            self.encoder = std::ptr::null_mut();
        }
    }
}

impl Drop for OpusWriter {
    fn drop(&mut self) {
        self.muxer = None;
        self.dispose();
    }
}

/// How the device is connected. WASAPI endpoint ids do not say; the words the
/// Swift apps store (`builtIn`, `bluetooth`, `usb`) are not guessed from a name.
pub fn transport_of_device(_id: &str) -> &'static str {
    "other"
}

pub fn remove_if_empty(path: &Path) {
    if std::fs::metadata(path).map(|m| m.len() == 0).unwrap_or(false) {
        let _ = std::fs::remove_file(path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unsafe_libopus::{opus_decode_float, opus_decoder_create, opus_decoder_destroy};

    fn tone(rate: f64, hertz: f64, frames: usize) -> Vec<f32> {
        (0..frames).map(|frame| ((frame as f64 * hertz * std::f64::consts::TAU / rate).sin() * 0.3) as f32).collect()
    }

    fn rms(samples: &[f32]) -> f64 {
        (samples.iter().map(|s| f64::from(*s) * f64::from(*s)).sum::<f64>() / samples.len() as f64).sqrt()
    }

    #[test]
    fn resampler_keeps_length_and_level() {
        for rate in [44_100.0, 16_000.0, 96_000.0] {
            let mut resampler = Resampler::new(rate, 48_000.0);
            let mut output = Vec::new();
            for chunk in tone(rate, 440.0, rate as usize).chunks(441) {
                resampler.process(chunk, &mut output);
            }
            resampler.finish(&mut output);
            assert!((output.len() as i64 - 48_000).abs() <= 2, "{} samples from {rate} Hz", output.len());
            let level = rms(&output[4_800..43_200]);
            assert!((level - 0.3 / 2f64.sqrt()).abs() < 0.005, "level {level} from {rate} Hz");
        }
    }

    #[test]
    fn resampler_removes_what_48k_cannot_carry() {
        // 30 kHz in a 96 kHz stream is above the 24 kHz the output can hold.
        let mut resampler = Resampler::new(96_000.0, 48_000.0);
        let mut output = Vec::new();
        resampler.process(&tone(96_000.0, 30_000.0, 96_000), &mut output);
        assert!(rms(&output[4_800..43_200]) < 0.01);
    }

    /// Packets of an Ogg stream, in order, read back from its page lacing.
    fn packets(bytes: &[u8]) -> Vec<Vec<u8>> {
        let mut out = Vec::new();
        let mut current = Vec::new();
        let mut at = 0;
        while at + 27 <= bytes.len() {
            assert_eq!(&bytes[at..at + 4], b"OggS");
            let segments = bytes[at + 26] as usize;
            let table = &bytes[at + 27..at + 27 + segments];
            let mut data = at + 27 + segments;
            for length in table {
                current.extend_from_slice(&bytes[data..data + *length as usize]);
                data += *length as usize;
                if *length < 255 {
                    out.push(std::mem::take(&mut current));
                }
            }
            at = data;
        }
        out
    }

    #[test]
    fn writes_decodable_ogg_opus() {
        let dir = tempfile::tempdir().unwrap();
        for rate in [48_000.0, 44_100.0, 16_000.0] {
            let path = dir.path().join(format!("tone_{rate}.opus"));
            let mut writer = OpusWriter::create(&path, rate, 1).unwrap();
            let frames = rate as usize;
            for chunk in tone(rate, 440.0, frames).chunks(4_096) {
                writer.write(chunk).unwrap();
            }
            assert_eq!(writer.finish().unwrap(), frames as u64);

            let bytes = std::fs::read(&path).unwrap();
            // ~24 kbps for 1 second ≈ 3 KB, plus Ogg/Opus headers.
            assert!(bytes.len() > 1_000 && bytes.len() < 12_000, "{} bytes at {rate} Hz", bytes.len());
            let packets = packets(&bytes);
            assert!(packets[0].starts_with(b"OpusHead") && packets[1].starts_with(b"OpusTags"));
            assert_eq!(u32::from_le_bytes(packets[0][12..16].try_into().unwrap()), rate as u32);

            // The audio decodes to one second of the same tone.
            let mut error = 0;
            let decoder = unsafe { opus_decoder_create(48_000, 1, &mut error) };
            assert!(!decoder.is_null() && error == 0);
            let mut decoded = Vec::new();
            let mut frame = vec![0f32; 5_760];
            for packet in &packets[2..] {
                let count = unsafe {
                    opus_decode_float(decoder, packet.as_ptr(), packet.len() as i32, frame.as_mut_ptr(), 5_760, 0)
                };
                assert!(count > 0, "libopus error {count} at {rate} Hz");
                decoded.extend_from_slice(&frame[..count as usize]);
            }
            unsafe { opus_decoder_destroy(decoder) };
            assert!(decoded.len() >= 48_000 && decoded.len() <= 48_000 + 2 * FRAME, "{} samples", decoded.len());
            let level = rms(&decoded[9_600..38_400]);
            assert!((level - 0.3 / 2f64.sqrt()).abs() < 0.03, "level {level} at {rate} Hz");
        }
    }

    #[test]
    fn refuses_stereo_and_keeps_no_empty_file() {
        let dir = tempfile::tempdir().unwrap();
        assert!(OpusWriter::create(&dir.path().join("x.opus"), 48_000.0, 2).is_err());
        assert!(!dir.path().join("x.opus").exists());
    }
}
