//! Just enough baseline-JPEG header parsing to drive VA-API's JPEG decoder: the hardware does
//! the entropy decoding, the application hands it the tables and the scan.

use crate::sys;

pub struct Component {
    pub id: u8,
    pub h: u8,
    pub v: u8,
    pub tq: u8,
}

pub struct Huffman {
    pub counts: [u8; 16],
    pub values: Vec<u8>,
}

pub struct Frame<'a> {
    pub width: u16,
    pub height: u16,
    pub components: Vec<Component>,
    /// Quantisation tables 0-3 in stream (zig-zag) order, which is what VA-API expects.
    pub quant: [Option<[u8; 64]>; 4],
    /// [class (0 = DC, 1 = AC)][table id 0-1]
    pub huffman: [[Option<Huffman>; 2]; 2],
    pub restart_interval: u16,
    /// (component id, DC table, AC table) in scan order
    pub scan_components: Vec<(u8, u8, u8)>,
    pub scan: &'a [u8],
}

fn be16(d: &[u8], i: usize) -> Result<usize, String> {
    d.get(i..i + 2)
        .map(|b| u16::from_be_bytes([b[0], b[1]]) as usize)
        .ok_or_else(|| "truncated".into())
}

pub fn parse(d: &[u8]) -> Result<Frame<'_>, String> {
    if d.len() < 4 || d[0] != 0xff || d[1] != 0xd8 {
        return Err("no SOI".into());
    }
    let mut f = Frame {
        width: 0,
        height: 0,
        components: Vec::new(),
        quant: [None; 4],
        huffman: Default::default(),
        restart_interval: 0,
        scan_components: Vec::new(),
        scan: &[],
    };
    let mut i = 2;
    loop {
        // Markers may be preceded by fill bytes (0xff)
        while d.get(i) == Some(&0xff) && d.get(i + 1) == Some(&0xff) {
            i += 1;
        }
        if d.get(i) != Some(&0xff) {
            return Err(format!("no marker at {i}"));
        }
        let marker = *d.get(i + 1).ok_or("truncated")?;
        let len = be16(d, i + 2)?;
        let seg = d.get(i + 4..i + 2 + len).ok_or("truncated segment")?;
        match marker {
            0xdb => {
                // DQT: one or more 8-bit tables
                let mut p = 0;
                while p < seg.len() {
                    let (pq, tq) = (seg[p] >> 4, (seg[p] & 15) as usize);
                    if pq != 0 || tq > 3 {
                        return Err("16-bit or bad quantisation table".into());
                    }
                    let t = seg.get(p + 1..p + 65).ok_or("short DQT")?;
                    f.quant[tq] = Some(t.try_into().unwrap());
                    p += 65;
                }
            }
            0xc4 => {
                // DHT: one or more tables
                let mut p = 0;
                while p < seg.len() {
                    let (tc, th) = ((seg[p] >> 4) as usize, (seg[p] & 15) as usize);
                    if tc > 1 || th > 1 {
                        return Err("bad Huffman table id".into());
                    }
                    let counts: [u8; 16] = seg.get(p + 1..p + 17).ok_or("short DHT")?.try_into().unwrap();
                    let n: usize = counts.iter().map(|&c| c as usize).sum();
                    let values = seg.get(p + 17..p + 17 + n).ok_or("short DHT")?.to_vec();
                    f.huffman[tc][th] = Some(Huffman { counts, values });
                    p += 17 + n;
                }
            }
            0xc0 => {
                // SOF0 (baseline)
                if !f.components.is_empty() {
                    return Err("second SOF".into());
                }
                let hdr = seg.get(..6).ok_or("short SOF")?;
                if hdr[0] != 8 {
                    return Err("not 8-bit".into());
                }
                f.height = be16(seg, 1)? as u16;
                f.width = be16(seg, 3)? as u16;
                if hdr[5] != 3 {
                    return Err(format!("{} components, want 3", hdr[5]));
                }
                for k in 0..hdr[5] as usize {
                    let c = seg.get(6 + 3 * k..9 + 3 * k).ok_or("short SOF")?;
                    f.components.push(Component { id: c[0], h: c[1] >> 4, v: c[1] & 15, tq: c[2] });
                }
            }
            0xc1..=0xcf if marker != 0xc4 && marker != 0xc8 && marker != 0xcc => {
                return Err(format!("unsupported JPEG type (SOF{:x})", marker - 0xc0));
            }
            0xdd => f.restart_interval = be16(seg, 0)? as u16,
            0xda => {
                // SOS: the entropy-coded data runs to EOI
                let n = *seg.first().ok_or("short SOS")? as usize;
                if n != 3 {
                    return Err(format!("{n} scan components, want 3"));
                }
                for k in 0..n {
                    let c = seg.get(1 + 2 * k..3 + 2 * k).ok_or("short SOS")?;
                    f.scan_components.push((c[0], c[1] >> 4, c[1] & 15));
                }
                let start = i + 2 + len;
                let mut end = d.len();
                while end > start + 2 && !(d[end - 2] == 0xff && d[end - 1] == 0xd9) {
                    end -= 1; // UVC frames can carry padding after EOI
                }
                f.scan = d.get(start..end.saturating_sub(2).max(start)).ok_or("truncated scan")?;
                break;
            }
            _ => {} // APPn, COM, ...
        }
        i += 2 + len;
    }
    if f.width == 0 || f.components.is_empty() || f.scan.is_empty() {
        return Err("incomplete JPEG".into());
    }
    f.check_layout()?;
    Ok(f)
}

impl Frame<'_> {
    /// The camera's layout: baseline, Y 2x1 and Cb/Cr 1x1 (4:2:2), which is what the shader's
    /// chroma scale assumes; anything else would be decoded into the wrong planes.
    fn check_layout(&self) -> Result<(), String> {
        let sampling: Vec<(u8, u8)> = self.components.iter().map(|c| (c.h, c.v)).collect();
        if sampling != [(2, 1), (1, 1), (1, 1)] {
            return Err(format!("unsupported sampling {sampling:?}, want 4:2:2 (Y 2x1, Cb/Cr 1x1)"));
        }
        if self.components.iter().any(|c| c.tq > 3) {
            return Err("bad quantisation table selector".into());
        }
        for (k, &(id, dc, ac)) in self.scan_components.iter().enumerate() {
            if id != self.components[k].id || dc > 1 || ac > 1 {
                return Err("scan does not match the frame components".into());
            }
        }
        Ok(())
    }

    fn mcu_size(&self) -> (u32, u32) {
        let hmax = self.components.iter().map(|c| c.h).max().unwrap_or(1) as u32;
        let vmax = self.components.iter().map(|c| c.v).max().unwrap_or(1) as u32;
        (8 * hmax, 8 * vmax)
    }

    pub fn picture_param(&self) -> sys::VAPictureParameterBufferJPEGBaseline {
        let mut p = sys::VAPictureParameterBufferJPEGBaseline::default();
        p.picture_width = self.width;
        p.picture_height = self.height;
        for (k, c) in self.components.iter().enumerate() {
            p.components[k].component_id = c.id;
            p.components[k].h_sampling_factor = c.h;
            p.components[k].v_sampling_factor = c.v;
            p.components[k].quantiser_table_selector = c.tq;
        }
        p.num_components = self.components.len() as u8;
        p
    }

    pub fn iq_matrix(&self) -> sys::VAIQMatrixBufferJPEGBaseline {
        let mut q = sys::VAIQMatrixBufferJPEGBaseline::default();
        for (k, t) in self.quant.iter().enumerate() {
            if let Some(t) = t {
                q.load_quantiser_table[k] = 1;
                q.quantiser_table[k] = *t;
            }
        }
        q
    }

    pub fn huffman_table(&self) -> Result<sys::VAHuffmanTableBufferJPEGBaseline, String> {
        let mut h = sys::VAHuffmanTableBufferJPEGBaseline::default();
        for id in 0..2 {
            let (Some(dc), Some(ac)) = (&self.huffman[0][id], &self.huffman[1][id]) else {
                continue;
            };
            if dc.values.len() > 12 || ac.values.len() > 162 {
                return Err("oversized Huffman table".into());
            }
            let t = &mut h.huffman_table[id];
            h.load_huffman_table[id] = 1;
            t.num_dc_codes = dc.counts;
            t.dc_values[..dc.values.len()].copy_from_slice(&dc.values);
            t.num_ac_codes = ac.counts;
            t.ac_values[..ac.values.len()].copy_from_slice(&ac.values);
        }
        if h.load_huffman_table[0] == 0 {
            return Err("no Huffman tables in the frame".into());
        }
        Ok(h)
    }

    pub fn slice_param(&self) -> sys::VASliceParameterBufferJPEGBaseline {
        let mut s = sys::VASliceParameterBufferJPEGBaseline::default();
        s.slice_data_size = self.scan.len() as u32;
        s.slice_data_flag = sys::VA_SLICE_DATA_FLAG_ALL;
        for (k, &(id, dc, ac)) in self.scan_components.iter().enumerate() {
            s.components[k].component_selector = id;
            s.components[k].dc_table_selector = dc;
            s.components[k].ac_table_selector = ac;
        }
        s.num_components = self.scan_components.len() as u8;
        s.restart_interval = self.restart_interval;
        let (mw, mh) = self.mcu_size();
        s.num_mcus = self.width.div_ceil(mw as u16) as u32 * self.height.div_ceil(mh as u16) as u32;
        s
    }
}
