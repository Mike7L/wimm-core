//! Replays raw mono float32 PCM through the live transcriber at real-time pace,
//! printing the text as it grows: `live_replay <file.raw> <sample rate>`.
//! Checks the helper end to end without a microphone.

#[cfg(target_os = "macos")]
fn main() -> anyhow::Result<()> {
    use std::time::Duration;
    use wimm_core::LiveTranscriber;

    let mut args = std::env::args().skip(1);
    let (Some(path), Some(rate)) = (args.next(), args.next()) else {
        anyhow::bail!("usage: live_replay <file.raw> <sample rate>");
    };
    let rate: u32 = rate.parse()?;
    let samples: Vec<f32> = std::fs::read(&path)?
        .chunks_exact(4)
        .map(|bytes| f32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
        .collect();

    let live = LiveTranscriber::start()?;
    let audio = live.begin(rate);
    let mut shown = String::new();
    for chunk in samples.chunks(rate as usize / 10) {
        audio.send(chunk.to_vec())?;
        std::thread::sleep(Duration::from_millis(100));
        let text = live.text();
        if text != shown {
            println!("… {text}");
            shown = text;
        }
    }
    drop(audio);
    println!("final: {}", live.finish(Duration::from_secs(120))?);
    Ok(())
}

#[cfg(not(target_os = "macos"))]
fn main() -> anyhow::Result<()> {
    anyhow::bail!("live_replay is macOS-only")
}
