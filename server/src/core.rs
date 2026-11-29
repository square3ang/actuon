#[repr(C)]
struct VerifyInput {
    chart: *const u8,
    chart_len: usize,
    replay: *const u8,
    replay_len: usize,
    format: u8,
}

#[repr(C)]
#[derive(Default, Debug, Clone, Copy, serde::Serialize, serde::Deserialize)]
pub struct Verified {
    pub ok: bool,
    pub clear: u8,
    pub gauge_type: u8,
    pub ex_score: u32,
    pub max_combo: u32,
    pub miss: u32,
    pub total_notes: u32,
    pub counts: [u32; 6],
    pub gauge_value: f32,
    pub seed: u64,
}

#[repr(C)]
struct RawChartInfo {
    title: [u8; 256],
    artist: [u8; 256],
}

#[derive(Default, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct ChartInfo {
    pub title: String,
    pub artist: String,
}

extern "C" {
    fn actuon_verify(
        input: *const VerifyInput,
        out: *mut Verified,
        info: *mut RawChartInfo,
    ) -> i32;
}

/// Up to the NUL. A cut can land inside a character, and a chart can hold anything, so this is lossy.
fn c_text(field: &[u8]) -> String {
    let end = field.iter().position(|b| *b == 0).unwrap_or(field.len());
    String::from_utf8_lossy(&field[..end]).into_owned()
}

pub fn verify(chart: &[u8], replay: &[u8], format: u8) -> Result<(ChartInfo, Verified), i32> {
    let input = VerifyInput {
        chart: chart.as_ptr(),
        chart_len: chart.len(),
        replay: replay.as_ptr(),
        replay_len: replay.len(),
        format,
    };
    let mut out = Verified::default();
    let mut raw = RawChartInfo {
        title: [0; 256],
        artist: [0; 256],
    };
    // SAFETY: the pointers outlive the call; the callee only reads `input` and writes `out` and `raw`.
    let rc = unsafe { actuon_verify(&input, &mut out, &mut raw) };
    if rc == 0 {
        Ok((
            ChartInfo {
                title: c_text(&raw.title),
                artist: c_text(&raw.artist),
            },
            out,
        ))
    } else {
        Err(rc)
    }
}
