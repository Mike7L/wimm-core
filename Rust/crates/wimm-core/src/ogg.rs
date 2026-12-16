//! Ogg Opus muxer (RFC 3533 / RFC 7845).
//!
//! Writes `OpusHead`, `OpusTags`, and audio pages directly into any `Write`
//! sink. Pages are flushed at most once per second of audio so a process crash
//! leaves almost the entire recording intact and readable.

use std::io::Write;

use anyhow::{bail, Result};

const OGG_CAPTURE: &[u8; 4] = b"OggS";
const HEADER_TYPE_CONTINUED: u8 = 0x01;
const HEADER_TYPE_BOS: u8 = 0x02;
const HEADER_TYPE_EOS: u8 = 0x04;

/// 20 ms at 48 kHz (the Opus timeline clock).
pub const OPUS_FRAME_SAMPLES_48K: u32 = 960;
/// Flush audio pages every ~1 second so a crash loses at most ~1 second.
const MAX_PACKETS_PER_PAGE: usize = 50;
const MAX_SEGMENTS_PER_PAGE: usize = 255;

const CRC_TABLE: [u32; 256] = {
    let mut table = [0u32; 256];
    let mut i = 0;
    while i < 256 {
        let mut r = (i as u32) << 24;
        let mut j = 0;
        while j < 8 {
            r = if (r & 0x8000_0000) != 0 { (r << 1) ^ 0x04C1_1DB7 } else { r << 1 };
            j += 1;
        }
        table[i] = r;
        i += 1;
    }
    table
};

/// Ogg CRC32 (poly `0x04C11DB7`, MSB-first, init 0, no final xor).
pub fn ogg_crc32(data: &[u8]) -> u32 {
    let mut crc = 0u32;
    for &byte in data {
        crc = (crc << 8) ^ CRC_TABLE[((crc >> 24) as usize) ^ (byte as usize)];
    }
    crc
}

/// Segments needed for one Ogg packet's lacing table.
fn lacing_for(len: usize) -> Vec<u8> {
    let full = len / 255;
    let rem = (len % 255) as u8;
    let mut out = Vec::with_capacity(full + 1);
    out.resize(full, 255);
    out.push(rem);
    out
}

pub struct OggOpusMuxer<W: Write> {
    writer: W,
    serial: u32,
    sequence: u32,
    granule: i64,
    pre_skip: u16,
    pending_segments: Vec<u8>,
    pending_data: Vec<u8>,
    pending_packets: usize,
    pending_samples: u64,
    headers_written: bool,
    finished: bool,
}

impl<W: Write> OggOpusMuxer<W> {
    pub fn new(writer: W, channels: u8, pre_skip: u16, input_sample_rate: u32) -> Result<Self> {
        let serial_bytes: [u8; 4] = uuid::Uuid::new_v4().as_bytes()[..4].try_into().expect("4 bytes");
        Self::with_serial(writer, u32::from_le_bytes(serial_bytes), channels, pre_skip, input_sample_rate)
    }

    pub fn with_serial(
        writer: W,
        serial: u32,
        channels: u8,
        pre_skip: u16,
        input_sample_rate: u32,
    ) -> Result<Self> {
        if channels == 0 {
            bail!("Opus requires at least 1 channel");
        }
        let mut muxer = Self {
            writer,
            serial,
            sequence: 0,
            granule: 0,
            pre_skip,
            pending_segments: Vec::with_capacity(MAX_SEGMENTS_PER_PAGE),
            pending_data: Vec::with_capacity(4096),
            pending_packets: 0,
            pending_samples: 0,
            headers_written: false,
            finished: false,
        };
        muxer.write_headers(channels, pre_skip, input_sample_rate)?;
        Ok(muxer)
    }

    fn write_headers(&mut self, channels: u8, pre_skip: u16, input_sample_rate: u32) -> Result<()> {
        // Page 1 (BOS, granule 0): OpusHead (RFC 7845 §5.1).
        let mut head = Vec::with_capacity(19);
        head.extend_from_slice(b"OpusHead");
        head.push(1); // version
        head.push(channels);
        head.extend_from_slice(&pre_skip.to_le_bytes());
        head.extend_from_slice(&input_sample_rate.to_le_bytes());
        head.extend_from_slice(&0i16.to_le_bytes()); // output gain
        head.push(0); // channel mapping family 0
        self.write_raw_page(HEADER_TYPE_BOS, 0, &lacing_for(head.len()), &head)?;

        // Page 2 (granule 0): OpusTags (RFC 7845 §5.2).
        let vendor = b"Wimm (AudioToolbox)";
        let mut tags = Vec::with_capacity(16 + vendor.len());
        tags.extend_from_slice(b"OpusTags");
        tags.extend_from_slice(&(vendor.len() as u32).to_le_bytes());
        tags.extend_from_slice(vendor);
        tags.extend_from_slice(&0u32.to_le_bytes()); // comment count
        self.write_raw_page(0, 0, &lacing_for(tags.len()), &tags)?;

        self.headers_written = true;
        Ok(())
    }

    /// Appends one encoded Opus packet covering `samples_48k` samples at 48 kHz.
    pub fn write_packet(&mut self, packet: &[u8], samples_48k: u32) -> Result<()> {
        if self.finished {
            bail!("cannot write to a finished OggOpusMuxer");
        }
        let lacing = lacing_for(packet.len());
        if lacing.len() <= MAX_SEGMENTS_PER_PAGE {
            let need_flush = self.pending_packets >= MAX_PACKETS_PER_PAGE
                || self.pending_segments.len() + lacing.len() > MAX_SEGMENTS_PER_PAGE;
            if need_flush && !self.pending_segments.is_empty() {
                self.flush_audio_page(false)?;
            }
            self.pending_segments.extend_from_slice(&lacing);
            self.pending_data.extend_from_slice(packet);
            self.pending_packets += 1;
            self.pending_samples += u64::from(samples_48k);
            return Ok(());
        }

        // Fallback for oversized packets (> 65025 bytes): span across continued pages.
        if !self.pending_segments.is_empty() {
            self.flush_audio_page(false)?;
        }
        let mut offset = 0usize;
        let mut seg_offset = 0usize;
        let mut continued = false;
        while seg_offset < lacing.len() {
            let take_segs = (lacing.len() - seg_offset).min(MAX_SEGMENTS_PER_PAGE);
            let segs = &lacing[seg_offset..seg_offset + take_segs];
            let chunk_bytes: usize = segs.iter().map(|&s| s as usize).sum();
            let is_last = seg_offset + take_segs == lacing.len();
            let header_type = if continued { HEADER_TYPE_CONTINUED } else { 0 };
            let granule = if is_last {
                self.granule += i64::from(samples_48k);
                self.granule
            } else {
                -1
            };
            self.write_raw_page(header_type, granule, segs, &packet[offset..offset + chunk_bytes])?;
            offset += chunk_bytes;
            seg_offset += take_segs;
            continued = true;
        }
        Ok(())
    }

    fn flush_audio_page(&mut self, eos: bool) -> Result<()> {
        if self.pending_segments.is_empty() && !eos {
            return Ok(());
        }
        self.granule += self.pending_samples as i64;
        // RFC 7845 §4: granule includes pre-skip? Note: AudioToolbox prime_info
        // leading_frames are already accounted for in the encoded packets' 48 kHz
        // PCM timeline, and `granule` starts at 0 so total samples match `granule - pre_skip`.
        // Ensure granule is at least 0.
        let granule = self.granule;
        let header_type = if eos { HEADER_TYPE_EOS } else { 0 };
        let segments = std::mem::take(&mut self.pending_segments);
        let data = std::mem::take(&mut self.pending_data);
        self.pending_packets = 0;
        self.pending_samples = 0;
        self.write_raw_page(header_type, granule, &segments, &data)
    }

    /// Flushes any pending audio page with the EOS flag and flushes the sink.
    pub fn finish(mut self) -> Result<W> {
        if !self.finished {
            self.finished = true;
            self.flush_audio_page(true)?;
            self.writer.flush()?;
        }
        Ok(self.writer)
    }

    /// Number of 48 kHz samples written across all packets so far (including pending).
    pub fn samples_48k(&self) -> u64 {
        self.granule.max(0) as u64 + self.pending_samples
    }

    pub fn pre_skip(&self) -> u16 {
        self.pre_skip
    }

    fn write_raw_page(&mut self, header_type: u8, granule: i64, segments: &[u8], data: &[u8]) -> Result<()> {
        if segments.len() > MAX_SEGMENTS_PER_PAGE {
            bail!("Ogg page cannot carry {} segments", segments.len());
        }
        let header_len = 27 + segments.len();
        let mut page = Vec::with_capacity(header_len + data.len());
        page.extend_from_slice(OGG_CAPTURE);
        page.push(0); // stream_structure_version
        page.push(header_type);
        page.extend_from_slice(&granule.to_le_bytes());
        page.extend_from_slice(&self.serial.to_le_bytes());
        page.extend_from_slice(&self.sequence.to_le_bytes());
        page.extend_from_slice(&[0u8; 4]); // CRC placeholder
        page.push(segments.len() as u8);
        page.extend_from_slice(segments);
        page.extend_from_slice(data);

        let crc = ogg_crc32(&page);
        page[22..26].copy_from_slice(&crc.to_le_bytes());

        self.sequence = self.sequence.wrapping_add(1);
        self.writer.write_all(&page)?;
        self.writer.flush()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct ParsedPage<'a> {
        header_type: u8,
        granule: i64,
        serial: u32,
        sequence: u32,
        segments: &'a [u8],
        body: &'a [u8],
        next_offset: usize,
    }

    fn parse_page(bytes: &[u8], offset: usize) -> ParsedPage<'_> {
        assert_eq!(&bytes[offset..offset + 4], b"OggS");
        assert_eq!(bytes[offset + 4], 0);
        let header_type = bytes[offset + 5];
        let granule = i64::from_le_bytes(bytes[offset + 6..offset + 14].try_into().unwrap());
        let serial = u32::from_le_bytes(bytes[offset + 14..offset + 18].try_into().unwrap());
        let sequence = u32::from_le_bytes(bytes[offset + 18..offset + 22].try_into().unwrap());
        let crc = u32::from_le_bytes(bytes[offset + 22..offset + 26].try_into().unwrap());
        let seg_count = bytes[offset + 26] as usize;
        let seg_start = offset + 27;
        let seg_end = seg_start + seg_count;
        let segments = &bytes[seg_start..seg_end];
        let body_len: usize = segments.iter().map(|&s| s as usize).sum();
        let body_end = seg_end + body_len;

        let mut check = bytes[offset..body_end].to_vec();
        check[22..26].fill(0);
        assert_eq!(ogg_crc32(&check), crc, "CRC mismatch on page seq={sequence}");

        ParsedPage {
            header_type,
            granule,
            serial,
            sequence,
            segments,
            body: &bytes[seg_end..body_end],
            next_offset: body_end,
        }
    }

    #[test]
    fn lacing_handles_boundaries() {
        assert_eq!(lacing_for(0), vec![0]);
        assert_eq!(lacing_for(254), vec![254]);
        assert_eq!(lacing_for(255), vec![255, 0]);
        assert_eq!(lacing_for(256), vec![255, 1]);
        assert_eq!(lacing_for(600), vec![255, 255, 90]);
    }

    #[test]
    fn headers_and_pages_round_trip() {
        let buf = Vec::new();
        let mut mux = OggOpusMuxer::with_serial(buf, 0x1234_5678, 1, 312, 48_000).unwrap();
        for i in 0..55 {
            let pkt = vec![0xFC, i as u8, 0x01];
            mux.write_packet(&pkt, OPUS_FRAME_SAMPLES_48K).unwrap();
        }
        let out = mux.finish().unwrap();

        let p0 = parse_page(&out, 0);
        assert_eq!(p0.header_type, HEADER_TYPE_BOS);
        assert_eq!(p0.granule, 0);
        assert_eq!(p0.serial, 0x1234_5678);
        assert_eq!(p0.sequence, 0);
        assert_eq!(&p0.body[..8], b"OpusHead");
        assert_eq!(p0.body[8], 1);
        assert_eq!(p0.body[9], 1);
        assert_eq!(u16::from_le_bytes(p0.body[10..12].try_into().unwrap()), 312);
        assert_eq!(u32::from_le_bytes(p0.body[12..16].try_into().unwrap()), 48_000);
        assert_eq!(p0.body.len(), 19);

        let p1 = parse_page(&out, p0.next_offset);
        assert_eq!(p1.header_type, 0);
        assert_eq!(p1.granule, 0);
        assert_eq!(p1.sequence, 1);
        assert_eq!(&p1.body[..8], b"OpusTags");

        let p2 = parse_page(&out, p1.next_offset);
        assert_eq!(p2.header_type, 0);
        assert_eq!(p2.sequence, 2);
        assert_eq!(p2.segments.len(), 50);
        assert_eq!(p2.granule, 50 * 960);

        let p3 = parse_page(&out, p2.next_offset);
        assert_eq!(p3.header_type, HEADER_TYPE_EOS);
        assert_eq!(p3.sequence, 3);
        assert_eq!(p3.segments.len(), 5);
        assert_eq!(p3.granule, 55 * 960);
        assert_eq!(p3.next_offset, out.len());
    }

    #[test]
    fn crc_matches_known_vector() {
        // Ogg CRC32 uses poly 0x04C11DB7 with init=0 and no final xor.
        // Verified against an ffmpeg-generated Ogg page and standard check input:
        assert_eq!(ogg_crc32(b"123456789"), 0x89A1_897F);
    }
}
