//! AAC/ADTS and Ogg/Opus writing through AudioToolbox, and the CoreAudio facts
//! cpal does not expose. Both formats stay readable if a crash cuts the file
//! short: ADTS frames carry their own headers, and Ogg pages flush every second.

use std::collections::VecDeque;
use std::ffi::c_void;
use std::fs::File;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::ptr;

use anyhow::{bail, Result};

use crate::ogg::{OggOpusMuxer, OPUS_FRAME_SAMPLES_48K};

type OSStatus = i32;

const fn fourcc(code: &[u8; 4]) -> u32 {
    u32::from_be_bytes(*code)
}

const AUDIO_FILE_AAC_ADTS: u32 = fourcc(b"adts");
const AUDIO_FORMAT_MPEG4_AAC: u32 = fourcc(b"aac ");
const AUDIO_FORMAT_OPUS: u32 = fourcc(b"opus");
const AUDIO_FORMAT_LINEAR_PCM: u32 = fourcc(b"lpcm");
const FORMAT_FLAG_IS_FLOAT: u32 = 1;
const FORMAT_FLAG_IS_PACKED: u32 = 8;
const FILE_FLAGS_ERASE: u32 = 1;
const EXT_PROPERTY_FILE_DATA_FORMAT: u32 = fourcc(b"ffmt");
const EXT_PROPERTY_CLIENT_DATA_FORMAT: u32 = fourcc(b"cfmt");
const EXT_PROPERTY_AUDIO_CONVERTER: u32 = fourcc(b"acnv");
const EXT_PROPERTY_CONVERTER_CONFIG: u32 = fourcc(b"accf");
const CONVERTER_ENCODE_BIT_RATE: u32 = fourcc(b"brat");
const CONVERTER_PRIME_INFO: u32 = fourcc(b"prim");
const CONVERTER_MAX_OUTPUT_PACKET_SIZE: u32 = fourcc(b"xops");
const NO_MORE_DATA_STATUS: OSStatus = fourcc(b"nodt") as i32;
const OPUS_SAMPLE_RATE: f64 = 48_000.0;
const OPUS_FRAMES_PER_PACKET: u32 = OPUS_FRAME_SAMPLES_48K;
const DEFAULT_OPUS_PRE_SKIP: u16 = 312;

pub const AAC_BIT_RATE: u32 = 96_000;
pub const AAC_FILE_EXTENSION: &str = "aac";
pub const OPUS_BIT_RATE: u32 = 24_000;
pub const OPUS_FILE_EXTENSION: &str = "opus";

#[repr(C)]
#[derive(Default)]
struct AudioStreamBasicDescription {
    sample_rate: f64,
    format_id: u32,
    format_flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels_per_frame: u32,
    bits_per_channel: u32,
    reserved: u32,
}

#[repr(C)]
struct AudioBuffer {
    number_channels: u32,
    data_byte_size: u32,
    data: *mut c_void,
}

#[repr(C)]
struct AudioBufferList {
    number_buffers: u32,
    buffers: [AudioBuffer; 1],
}

#[repr(C)]
struct AudioObjectPropertyAddress {
    selector: u32,
    scope: u32,
    element: u32,
}

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct AudioStreamPacketDescription {
    start_offset: i64,
    variable_frames: u32,
    data_byte_size: u32,
}

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct AudioConverterPrimeInfo {
    leading_frames: u32,
    trailing_frames: u32,
}

type AudioConverterInputDataProc = extern "C" fn(
    converter: *mut c_void,
    io_number_data_packets: *mut u32,
    io_data: *mut AudioBufferList,
    out_data_packet_description: *mut *mut AudioStreamPacketDescription,
    in_user_data: *mut c_void,
) -> OSStatus;

#[link(name = "AudioToolbox", kind = "framework")]
extern "C" {
    fn ExtAudioFileOpenURL(url: *const c_void, out_file: *mut *mut c_void) -> OSStatus;
    fn ExtAudioFileCreateWithURL(
        url: *const c_void,
        file_type: u32,
        stream_description: *const AudioStreamBasicDescription,
        channel_layout: *const c_void,
        flags: u32,
        out_file: *mut *mut c_void,
    ) -> OSStatus;
    fn ExtAudioFileSetProperty(file: *mut c_void, id: u32, size: u32, data: *const c_void) -> OSStatus;
    fn ExtAudioFileGetProperty(file: *mut c_void, id: u32, size: *mut u32, data: *mut c_void) -> OSStatus;
    fn ExtAudioFileRead(file: *mut c_void, io_frames: *mut u32, data: *mut AudioBufferList) -> OSStatus;
    fn ExtAudioFileWrite(file: *mut c_void, frames: u32, data: *const AudioBufferList) -> OSStatus;
    fn ExtAudioFileDispose(file: *mut c_void) -> OSStatus;
    fn AudioConverterNew(
        source_format: *const AudioStreamBasicDescription,
        destination_format: *const AudioStreamBasicDescription,
        out_converter: *mut *mut c_void,
    ) -> OSStatus;
    fn AudioConverterGetProperty(
        converter: *mut c_void,
        id: u32,
        io_size: *mut u32,
        out_data: *mut c_void,
    ) -> OSStatus;
    fn AudioConverterSetProperty(converter: *mut c_void, id: u32, size: u32, data: *const c_void) -> OSStatus;
    fn AudioConverterFillComplexBuffer(
        converter: *mut c_void,
        input_proc: AudioConverterInputDataProc,
        input_user_data: *mut c_void,
        io_output_data_packet_size: *mut u32,
        out_output_data: *mut AudioBufferList,
        out_packet_description: *mut AudioStreamPacketDescription,
    ) -> OSStatus;
    fn AudioConverterDispose(converter: *mut c_void) -> OSStatus;
}

#[link(name = "CoreAudio", kind = "framework")]
extern "C" {
    fn AudioObjectGetPropertyDataSize(
        object: u32,
        address: *const AudioObjectPropertyAddress,
        qualifier_size: u32,
        qualifier: *const c_void,
        out_size: *mut u32,
    ) -> OSStatus;
    fn AudioObjectGetPropertyData(
        object: u32,
        address: *const AudioObjectPropertyAddress,
        qualifier_size: u32,
        qualifier: *const c_void,
        io_size: *mut u32,
        out_data: *mut c_void,
    ) -> OSStatus;
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFURLCreateFromFileSystemRepresentation(
        allocator: *const c_void,
        buffer: *const u8,
        length: isize,
        is_directory: u8,
    ) -> *const c_void;
    fn CFStringGetCString(string: *const c_void, buffer: *mut u8, size: isize, encoding: u32) -> u8;
    fn CFRelease(object: *const c_void);
}

/// The AAC encoder refuses 96 kbps below 44.1 kHz (a Bluetooth headset mic runs
/// at 8/16/24 kHz), so such input is written at 48 kHz; the file converts.
pub fn file_sample_rate(input_rate: f64) -> f64 {
    if (44_100.0..=48_000.0).contains(&input_rate) {
        input_rate
    } else {
        48_000.0
    }
}

/// Writes interleaved `f32` PCM into an AAC/ADTS file.
pub struct AacWriter {
    file: *mut c_void,
    channels: u32,
    frames_written: u64,
}

// SAFETY: the ExtAudioFile is used by one thread at a time; `AacWriter` is moved
// to the writer thread and never shared.
unsafe impl Send for AacWriter {}

impl AacWriter {
    /// `channels` is 1 or 2; `sample_rate` is the rate of the PCM handed to `write`.
    pub fn create(path: &Path, sample_rate: f64, channels: u32) -> Result<AacWriter> {
        if !(1..=2).contains(&channels) {
            bail!("AAC writer takes 1 or 2 channels, not {channels}");
        }
        let bytes = path.as_os_str().as_bytes();
        // SAFETY: every pointer handed over outlives its call; statuses are checked
        // before a returned value is used; the URL is released on every path.
        unsafe {
            let url = CFURLCreateFromFileSystemRepresentation(ptr::null(), bytes.as_ptr(), bytes.len() as isize, 0);
            if url.is_null() {
                bail!("could not make a file URL for {}", path.display());
            }
            let file_format = AudioStreamBasicDescription {
                sample_rate: file_sample_rate(sample_rate),
                format_id: AUDIO_FORMAT_MPEG4_AAC,
                channels_per_frame: channels,
                ..Default::default()
            };
            let mut file: *mut c_void = ptr::null_mut();
            let status = ExtAudioFileCreateWithURL(
                url,
                AUDIO_FILE_AAC_ADTS,
                &file_format,
                ptr::null(),
                FILE_FLAGS_ERASE,
                &mut file,
            );
            CFRelease(url);
            if status != 0 || file.is_null() {
                remove_if_empty(path);
                bail!("could not create the AAC file ({}): {}", describe(status), path.display());
            }
            let writer = AacWriter { file, channels, frames_written: 0 };

            let client_format = AudioStreamBasicDescription {
                sample_rate,
                format_id: AUDIO_FORMAT_LINEAR_PCM,
                format_flags: FORMAT_FLAG_IS_FLOAT | FORMAT_FLAG_IS_PACKED,
                bytes_per_packet: 4 * channels,
                frames_per_packet: 1,
                bytes_per_frame: 4 * channels,
                channels_per_frame: channels,
                bits_per_channel: 32,
                reserved: 0,
            };
            let status = ExtAudioFileSetProperty(
                writer.file,
                EXT_PROPERTY_CLIENT_DATA_FORMAT,
                size_of::<AudioStreamBasicDescription>() as u32,
                (&client_format as *const AudioStreamBasicDescription).cast(),
            );
            if status != 0 {
                drop(writer);
                remove_if_empty(path);
                bail!("the AAC encoder refused {sample_rate} Hz / {channels} ch input ({})", describe(status));
            }
            writer.set_bit_rate(AAC_BIT_RATE);
            Ok(writer)
        }
    }

    /// Best effort: an encoder that refuses the rate keeps its default.
    unsafe fn set_bit_rate(&self, bit_rate: u32) {
        let mut converter: *mut c_void = ptr::null_mut();
        let mut size = size_of::<*mut c_void>() as u32;
        let status = ExtAudioFileGetProperty(
            self.file,
            EXT_PROPERTY_AUDIO_CONVERTER,
            &mut size,
            (&mut converter as *mut *mut c_void).cast(),
        );
        if status != 0 || converter.is_null() {
            return;
        }
        let status = AudioConverterSetProperty(
            converter,
            CONVERTER_ENCODE_BIT_RATE,
            size_of::<u32>() as u32,
            (&bit_rate as *const u32).cast(),
        );
        if status == 0 {
            // The file must re-read the converter's settings after a change.
            let config: *const c_void = ptr::null();
            ExtAudioFileSetProperty(
                self.file,
                EXT_PROPERTY_CONVERTER_CONFIG,
                size_of::<*const c_void>() as u32,
                (&config as *const *const c_void).cast(),
            );
        }
    }

    /// Appends interleaved samples; a trailing partial frame is ignored.
    pub fn write(&mut self, samples: &[f32]) -> Result<()> {
        let frames = samples.len() / self.channels as usize;
        if frames == 0 {
            return Ok(());
        }
        let byte_size = frames * self.channels as usize * size_of::<f32>();
        let list = AudioBufferList {
            number_buffers: 1,
            buffers: [AudioBuffer {
                number_channels: self.channels,
                data_byte_size: byte_size as u32,
                data: samples.as_ptr() as *mut c_void,
            }],
        };
        // SAFETY: `list` points at `byte_size` readable bytes of `samples`, which
        // outlive the call; ExtAudioFileWrite only reads them.
        let status = unsafe { ExtAudioFileWrite(self.file, frames as u32, &list) };
        if status != 0 {
            bail!("writing audio failed ({})", describe(status));
        }
        self.frames_written += frames as u64;
        Ok(())
    }

    pub fn frames_written(&self) -> u64 {
        self.frames_written
    }

    /// Flushes the encoder and closes the file.
    pub fn finish(mut self) -> Result<u64> {
        let frames = self.frames_written;
        let status = self.dispose();
        if status != 0 {
            bail!("closing the audio file failed ({})", describe(status));
        }
        Ok(frames)
    }

    fn dispose(&mut self) -> OSStatus {
        if self.file.is_null() {
            return 0;
        }
        // SAFETY: `file` is the live ExtAudioFile this writer created; it is
        // cleared so it is disposed once.
        let status = unsafe { ExtAudioFileDispose(self.file) };
        self.file = ptr::null_mut();
        status
    }
}

impl Drop for AacWriter {
    fn drop(&mut self) {
        self.dispose();
    }
}

struct OpusInput {
    queue: VecDeque<f32>,
    staged: Vec<f32>,
    eof: bool,
}

extern "C" fn opus_input_proc(
    _converter: *mut c_void,
    io_number_data_packets: *mut u32,
    io_data: *mut AudioBufferList,
    _out_data_packet_description: *mut *mut AudioStreamPacketDescription,
    in_user_data: *mut c_void,
) -> OSStatus {
    // SAFETY: `in_user_data` points to `OpusWriter.input` for the duration of
    // `AudioConverterFillComplexBuffer`, and `staged` lives until the next call.
    unsafe {
        let input = &mut *(in_user_data as *mut OpusInput);
        let list = &mut *io_data;
        input.staged.clear();
        if input.queue.is_empty() {
            *io_number_data_packets = 0;
            list.buffers[0].data_byte_size = 0;
            list.buffers[0].data = ptr::null_mut();
            return if input.eof { 0 } else { NO_MORE_DATA_STATUS };
        }
        let wanted = (*io_number_data_packets as usize).max(1);
        let take = wanted.min(input.queue.len());
        input.staged.extend(input.queue.drain(..take));
        *io_number_data_packets = take as u32;
        list.buffers[0].number_channels = 1;
        list.buffers[0].data_byte_size = (take * size_of::<f32>()) as u32;
        list.buffers[0].data = input.staged.as_mut_ptr().cast();
        0
    }
}

/// Encodes mono `f32` PCM to Opus via AudioToolbox and muxes it into Ogg pages.
pub struct OpusWriter {
    converter: *mut c_void,
    muxer: Option<OggOpusMuxer<File>>,
    input: Box<OpusInput>,
    out_buf: Vec<u8>,
    frames_written: u64,
}

// SAFETY: `OpusWriter` is owned by one writer thread at a time and never shared.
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

        let source_format = AudioStreamBasicDescription {
            sample_rate,
            format_id: AUDIO_FORMAT_LINEAR_PCM,
            format_flags: FORMAT_FLAG_IS_FLOAT | FORMAT_FLAG_IS_PACKED,
            bytes_per_packet: 4,
            frames_per_packet: 1,
            bytes_per_frame: 4,
            channels_per_frame: 1,
            bits_per_channel: 32,
            reserved: 0,
        };
        let dest_format = AudioStreamBasicDescription {
            sample_rate: OPUS_SAMPLE_RATE,
            format_id: AUDIO_FORMAT_OPUS,
            frames_per_packet: OPUS_FRAMES_PER_PACKET,
            channels_per_frame: 1,
            ..Default::default()
        };

        let mut converter: *mut c_void = ptr::null_mut();
        // SAFETY: formats are valid POD structs; converter is checked and disposed on error.
        let (max_packet_size, pre_skip) = unsafe {
            let status = AudioConverterNew(&source_format, &dest_format, &mut converter);
            if status != 0 || converter.is_null() {
                bail!("could not create the Opus encoder for {sample_rate} Hz ({})", describe(status));
            }
            let bit_rate = OPUS_BIT_RATE;
            let status = AudioConverterSetProperty(
                converter,
                CONVERTER_ENCODE_BIT_RATE,
                size_of::<u32>() as u32,
                (&bit_rate as *const u32).cast(),
            );
            if status != 0 {
                AudioConverterDispose(converter);
                bail!("the Opus encoder refused {OPUS_BIT_RATE} bps ({})", describe(status));
            }

            let mut max_packet = 0u32;
            let mut size = size_of::<u32>() as u32;
            let max_status = AudioConverterGetProperty(
                converter,
                CONVERTER_MAX_OUTPUT_PACKET_SIZE,
                &mut size,
                (&mut max_packet as *mut u32).cast(),
            );
            let max_packet_size = if max_status == 0 && max_packet > 0 { max_packet as usize } else { 4096 };

            let mut prime = AudioConverterPrimeInfo::default();
            let mut prime_size = size_of::<AudioConverterPrimeInfo>() as u32;
            let prime_status = AudioConverterGetProperty(
                converter,
                CONVERTER_PRIME_INFO,
                &mut prime_size,
                (&mut prime as *mut AudioConverterPrimeInfo).cast(),
            );
            let pre_skip = if prime_status == 0 {
                u16::try_from(prime.leading_frames).unwrap_or(DEFAULT_OPUS_PRE_SKIP)
            } else {
                DEFAULT_OPUS_PRE_SKIP
            };
            (max_packet_size, pre_skip)
        };

        let file = match File::create(path) {
            Ok(file) => file,
            Err(error) => {
                unsafe { AudioConverterDispose(converter) };
                return Err(error.into());
            }
        };
        let muxer = match OggOpusMuxer::new(file, 1, pre_skip, sample_rate.round().max(1.0) as u32) {
            Ok(muxer) => muxer,
            Err(error) => {
                unsafe { AudioConverterDispose(converter) };
                remove_if_empty(path);
                return Err(error);
            }
        };

        Ok(OpusWriter {
            converter,
            muxer: Some(muxer),
            input: Box::new(OpusInput { queue: VecDeque::new(), staged: Vec::new(), eof: false }),
            out_buf: vec![0u8; max_packet_size],
            frames_written: 0,
        })
    }

    /// Appends mono `f32` PCM samples and flushes any completed Opus packets.
    pub fn write(&mut self, samples: &[f32]) -> Result<()> {
        if samples.is_empty() {
            return Ok(());
        }
        self.input.queue.extend(samples);
        self.frames_written += samples.len() as u64;
        self.drain_packets()
    }

    fn drain_packets(&mut self) -> Result<()> {
        loop {
            let mut out_packets: u32 = 1;
            let mut out_list = AudioBufferList {
                number_buffers: 1,
                buffers: [AudioBuffer {
                    number_channels: 1,
                    data_byte_size: self.out_buf.len() as u32,
                    data: self.out_buf.as_mut_ptr().cast(),
                }],
            };
            let mut pkt_desc = AudioStreamPacketDescription::default();
            // SAFETY: `self.converter` is live; `self.input` and `self.out_buf` outlive the call.
            let status = unsafe {
                AudioConverterFillComplexBuffer(
                    self.converter,
                    opus_input_proc,
                    (&mut *self.input as *mut OpusInput).cast(),
                    &mut out_packets,
                    &mut out_list,
                    &mut pkt_desc,
                )
            };
            if (status == 0 || status == NO_MORE_DATA_STATUS) && out_packets > 0 {
                let byte_size = pkt_desc.data_byte_size as usize;
                let start = pkt_desc.start_offset.max(0) as usize;
                if byte_size > 0 && start + byte_size <= self.out_buf.len() {
                    if let Some(muxer) = &mut self.muxer {
                        muxer.write_packet(&self.out_buf[start..start + byte_size], OPUS_FRAMES_PER_PACKET)?;
                    }
                }
            }
            if status == NO_MORE_DATA_STATUS {
                break;
            }
            if status != 0 {
                bail!("Opus encoding failed ({})", describe(status));
            }
            if out_packets == 0 {
                break;
            }
        }
        Ok(())
    }

    pub fn frames_written(&self) -> u64 {
        self.frames_written
    }

    /// Signals EOF, flushes the remaining Opus packets and EOS Ogg page, and closes.
    pub fn finish(mut self) -> Result<u64> {
        self.input.eof = true;
        self.drain_packets()?;
        if let Some(muxer) = self.muxer.take() {
            muxer.finish()?;
        }
        let status = self.dispose();
        if status != 0 {
            bail!("closing the Opus encoder failed ({})", describe(status));
        }
        Ok(self.frames_written)
    }

    fn dispose(&mut self) -> OSStatus {
        if self.converter.is_null() {
            return 0;
        }
        let status = unsafe { AudioConverterDispose(self.converter) };
        self.converter = ptr::null_mut();
        status
    }
}

impl Drop for OpusWriter {
    fn drop(&mut self) {
        self.muxer = None;
        self.dispose();
    }
}

/// Decodes any AudioToolbox-readable audio file to mono f32 and encodes it as
/// 24 kbps Ogg Opus. Used for offline testing and WER benchmarking.
pub fn encode_file_to_opus(input_path: &Path, output_path: &Path) -> Result<()> {
    let bytes = input_path.as_os_str().as_bytes();
    let mut file: *mut c_void = ptr::null_mut();
    let file_rate = unsafe {
        let url = CFURLCreateFromFileSystemRepresentation(ptr::null(), bytes.as_ptr(), bytes.len() as isize, 0);
        if url.is_null() {
            bail!("could not make a file URL for {}", input_path.display());
        }
        let status = ExtAudioFileOpenURL(url, &mut file);
        CFRelease(url);
        if status != 0 || file.is_null() {
            bail!("could not open {} ({})", input_path.display(), describe(status));
        }

        let mut file_format = AudioStreamBasicDescription::default();
        let mut size = size_of::<AudioStreamBasicDescription>() as u32;
        let status = ExtAudioFileGetProperty(
            file,
            EXT_PROPERTY_FILE_DATA_FORMAT,
            &mut size,
            (&mut file_format as *mut AudioStreamBasicDescription).cast(),
        );
        if status != 0 {
            ExtAudioFileDispose(file);
            bail!("could not inspect {} ({})", input_path.display(), describe(status));
        }
        let rate = if file_format.sample_rate > 0.0 { file_format.sample_rate } else { OPUS_SAMPLE_RATE };
        let client_format = AudioStreamBasicDescription {
            sample_rate: rate,
            format_id: AUDIO_FORMAT_LINEAR_PCM,
            format_flags: FORMAT_FLAG_IS_FLOAT | FORMAT_FLAG_IS_PACKED,
            bytes_per_packet: 4,
            frames_per_packet: 1,
            bytes_per_frame: 4,
            channels_per_frame: 1,
            bits_per_channel: 32,
            reserved: 0,
        };
        let status = ExtAudioFileSetProperty(
            file,
            EXT_PROPERTY_CLIENT_DATA_FORMAT,
            size_of::<AudioStreamBasicDescription>() as u32,
            (&client_format as *const AudioStreamBasicDescription).cast(),
        );
        if status != 0 {
            ExtAudioFileDispose(file);
            bail!("could not decode {} to mono f32 ({})", input_path.display(), describe(status));
        }
        rate
    };

    struct Guard(*mut c_void);
    impl Drop for Guard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { ExtAudioFileDispose(self.0) };
            }
        }
    }
    let _guard = Guard(file);

    let mut writer = OpusWriter::create(output_path, file_rate, 1)?;
    let mut buf = vec![0f32; 8192];
    loop {
        let mut frames = buf.len() as u32;
        let mut list = AudioBufferList {
            number_buffers: 1,
            buffers: [AudioBuffer {
                number_channels: 1,
                data_byte_size: (buf.len() * size_of::<f32>()) as u32,
                data: buf.as_mut_ptr().cast(),
            }],
        };
        let status = unsafe { ExtAudioFileRead(file, &mut frames, &mut list) };
        if status != 0 {
            bail!("reading {} failed ({})", input_path.display(), describe(status));
        }
        if frames == 0 {
            break;
        }
        writer.write(&buf[..frames as usize])?;
    }
    writer.finish()?;
    Ok(())
}

/// A refused writer leaves a 0-byte file behind; it holds no audio.
pub fn remove_if_empty(path: &Path) {
    if std::fs::metadata(path).map(|m| m.len() == 0).unwrap_or(false) {
        let _ = std::fs::remove_file(path);
    }
}

/// An OSStatus as its four-character code when it is one, else the number.
fn describe(status: OSStatus) -> String {
    let bytes = (status as u32).to_be_bytes();
    if bytes.iter().all(|b| b.is_ascii_graphic() || *b == b' ') {
        format!("'{}'", String::from_utf8_lossy(&bytes))
    } else {
        status.to_string()
    }
}

// MARK: - Device transport

const SYSTEM_OBJECT: u32 = 1;
const SCOPE_GLOBAL: u32 = fourcc(b"glob");
const HARDWARE_PROPERTY_DEVICES: u32 = fourcc(b"dev#");
const DEVICE_PROPERTY_UID: u32 = fourcc(b"uid ");
const DEVICE_PROPERTY_TRANSPORT: u32 = fourcc(b"tran");
const STRING_ENCODING_UTF8: u32 = 0x0800_0100;

/// How the device with this CoreAudio UID is connected, in the words the Swift
/// apps store: `builtIn`, `bluetooth`, `usb` or `other`.
pub fn transport_of_device(uid: &str) -> &'static str {
    // SAFETY: each property read passes a buffer of the size CoreAudio reported
    // (or of the fixed type the property is documented to return) and checks the
    // status before using it.
    unsafe {
        let address = |selector| AudioObjectPropertyAddress { selector, scope: SCOPE_GLOBAL, element: 0 };
        let devices_address = address(HARDWARE_PROPERTY_DEVICES);
        let mut size = 0u32;
        if AudioObjectGetPropertyDataSize(SYSTEM_OBJECT, &devices_address, 0, ptr::null(), &mut size) != 0 {
            return "other";
        }
        let mut devices = vec![0u32; size as usize / size_of::<u32>()];
        if AudioObjectGetPropertyData(
            SYSTEM_OBJECT,
            &devices_address,
            0,
            ptr::null(),
            &mut size,
            devices.as_mut_ptr().cast(),
        ) != 0
        {
            return "other";
        }
        devices.truncate(size as usize / size_of::<u32>());

        for device in devices {
            let uid_address = address(DEVICE_PROPERTY_UID);
            let mut string: *const c_void = ptr::null();
            let mut size = size_of::<*const c_void>() as u32;
            let status = AudioObjectGetPropertyData(
                device,
                &uid_address,
                0,
                ptr::null(),
                &mut size,
                (&mut string as *mut *const c_void).cast(),
            );
            if status != 0 || string.is_null() {
                continue;
            }
            let mut buffer = [0u8; 1024];
            let converted =
                CFStringGetCString(string, buffer.as_mut_ptr(), buffer.len() as isize, STRING_ENCODING_UTF8);
            // The UID is returned under the create rule.
            CFRelease(string);
            let end = buffer.iter().position(|b| *b == 0).unwrap_or(0);
            if converted == 0 || &buffer[..end] != uid.as_bytes() {
                continue;
            }

            let transport_address = address(DEVICE_PROPERTY_TRANSPORT);
            let mut transport = 0u32;
            let mut size = size_of::<u32>() as u32;
            let status = AudioObjectGetPropertyData(
                device,
                &transport_address,
                0,
                ptr::null(),
                &mut size,
                (&mut transport as *mut u32).cast(),
            );
            if status != 0 {
                return "other";
            }
            return match &transport.to_be_bytes() {
                b"bltn" => "builtIn",
                b"blue" | b"blea" => "bluetooth",
                b"usb " => "usb",
                _ => "other",
            };
        }
    }
    "other"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn low_rates_are_written_at_48k() {
        assert_eq!(file_sample_rate(48_000.0), 48_000.0);
        assert_eq!(file_sample_rate(44_100.0), 44_100.0);
        assert_eq!(file_sample_rate(16_000.0), 48_000.0);
        assert_eq!(file_sample_rate(96_000.0), 48_000.0);
    }

    /// Encodes a second of tone and checks the file is real ADTS AAC.
    #[test]
    fn writes_readable_adts() {
        let dir = tempfile::tempdir().unwrap();
        for (rate, channels) in [(48_000.0, 1u32), (44_100.0, 2), (16_000.0, 1)] {
            let path = dir.path().join(format!("tone_{rate}_{channels}.aac"));
            let mut writer = AacWriter::create(&path, rate, channels).unwrap();
            let frames = rate as usize;
            let mut samples = Vec::with_capacity(frames * channels as usize);
            for frame in 0..frames {
                let value = (frame as f32 * 440.0 * std::f32::consts::TAU / rate as f32).sin() * 0.3;
                for _ in 0..channels {
                    samples.push(value);
                }
            }
            for chunk in samples.chunks(4_096 * channels as usize) {
                writer.write(chunk).unwrap();
            }
            assert_eq!(writer.finish().unwrap(), frames as u64);

            let bytes = std::fs::read(&path).unwrap();
            // ADTS syncword: 12 set bits.
            assert!(bytes.len() > 2_000, "{} bytes at {rate} Hz", bytes.len());
            assert_eq!((bytes[0], bytes[1] & 0xF0), (0xFF, 0xF0));
            // ~96 kbps for one second, with generous room for encoder priming.
            assert!(bytes.len() < 40_000, "{} bytes at {rate} Hz", bytes.len());
        }
    }

    #[test]
    fn refused_writer_leaves_no_empty_file() {
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("no-such-dir").join("a.aac");
        assert!(AacWriter::create(&missing, 48_000.0, 1).is_err());
        assert!(AacWriter::create(&dir.path().join("b.aac"), 48_000.0, 3).is_err());
        assert!(!dir.path().join("b.aac").exists());
    }

    #[test]
    fn unknown_device_is_other() {
        assert_eq!(transport_of_device("no-such-device-uid"), "other");
    }

    #[test]
    fn writes_readable_ogg_opus() {
        let dir = tempfile::tempdir().unwrap();
        for rate in [48_000.0, 44_100.0, 16_000.0] {
            let path = dir.path().join(format!("tone_{rate}.opus"));
            let mut writer = OpusWriter::create(&path, rate, 1).unwrap();
            let frames = rate as usize;
            let samples: Vec<f32> = (0..frames)
                .map(|frame| (frame as f32 * 440.0 * std::f32::consts::TAU / rate as f32).sin() * 0.3)
                .collect();
            for chunk in samples.chunks(4_096) {
                writer.write(chunk).unwrap();
            }
            assert_eq!(writer.finish().unwrap(), frames as u64);

            let bytes = std::fs::read(&path).unwrap();
            assert!(bytes.starts_with(b"OggS"), "missing OggS magic at {rate} Hz");
            assert!(bytes.windows(8).any(|w| w == b"OpusHead"));
            assert!(bytes.windows(8).any(|w| w == b"OpusTags"));
            // ~24 kbps for 1 second ≈ 3 KB, plus Ogg/Opus headers.
            assert!(bytes.len() > 1_000 && bytes.len() < 12_000, "{} bytes at {rate} Hz", bytes.len());
        }
    }
}
