use crate::contract::{fields, sha256, terminal_control, Failure, Result};
use png::{BitDepth, ColorType, Decoder, Encoder, Transformations};
use std::io::Cursor;

pub const WIDTH: usize = 284;
pub const HEIGHT: usize = 96;
pub const PNG_LIMIT: usize = 1_048_576;
const HEADER: &[u8] = b"\x1b!o\r\nSIZE 14.0 mm,40.0 mm\r\nGAP 5.0 mm,0 mm\r\nDIRECTION 1,1\r\nDENSITY 15\r\nCLS\r\nBITMAP 0,0,12,284,1,";
const TRAILER: &[u8] = b"\r\nPRINT 1\r\n";

pub struct Bitmap {
    // Row major from the top left. Zero is black, one is white.
    pixels: Vec<u8>,
}

impl Bitmap {
    fn white() -> Self {
        Self {
            pixels: vec![1; WIDTH * HEIGHT],
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        let start = HEADER.len();
        let stride = HEIGHT / 8;
        let mut job = HEADER.to_vec();
        job.resize(start + WIDTH * stride, 0);
        for (y, row) in self.pixels.chunks_exact(WIDTH).enumerate() {
            let rotate_x = HEIGHT - 1 - y;
            for (x, pixel) in row.iter().enumerate() {
                job[start + x * stride + rotate_x / 8] |= pixel << (7 - rotate_x % 8);
            }
        }
        job.extend_from_slice(TRAILER);
        job
    }

    pub fn preview(&self) -> Result<Vec<u8>> {
        let mut png = Vec::new();
        let mut encoder = Encoder::new(&mut png, WIDTH as u32, HEIGHT as u32);
        encoder.set_color(ColorType::Grayscale);
        encoder.set_depth(BitDepth::Eight);
        let fail = |_| Failure::new("render_failed", "Could not create the preview PNG.");
        let mut writer = encoder.write_header().map_err(fail)?;
        let gray: Vec<_> = self.pixels.iter().map(|p| p * 255).collect();
        writer.write_image_data(&gray).map_err(fail)?;
        writer.finish().map_err(fail)?;
        Ok(png)
    }

    pub fn from_png(bytes: &[u8]) -> Result<Self> {
        let invalid = || {
            Failure::new(
                "png_invalid",
                "Expected a complete static PNG within the canvas dimensions.",
            )
        };
        if !is_static_png(bytes) {
            return Err(invalid());
        }
        let mut decoder = Decoder::new_with_limits(
            Cursor::new(bytes),
            png::Limits {
                bytes: 2 * PNG_LIMIT,
            },
        );
        decoder.set_transformations(Transformations::normalize_to_color8());
        let mut reader = decoder.read_info().map_err(|_| invalid())?;
        let source = reader.info();
        if !(1..=WIDTH as u32).contains(&source.width)
            || !(1..=HEIGHT as u32).contains(&source.height)
        {
            return Err(invalid());
        }
        let mut buf = vec![0; reader.output_buffer_size().ok_or_else(invalid)?];
        let frame = reader.next_frame(&mut buf).map_err(|_| invalid())?;
        let (w, h) = (frame.width as usize, frame.height as usize);
        let left = (WIDTH - w) / 2;
        let top = (HEIGHT - h) / 2;
        let mut bitmap = Self::white();
        for (i, pixel) in buf[..frame.buffer_size()]
            .chunks_exact(frame.color_type.samples())
            .enumerate()
        {
            let (r, g, b, a) = match *pixel {
                [v] => (v, v, v, 255),
                [v, a] => (v, v, v, a),
                [r, g, b] => (r, g, b, 255),
                [r, g, b, a] => (r, g, b, a),
                _ => return Err(invalid()),
            };
            let flatten = |v| (u32::from(v) * u32::from(a) + 127) / 255 + u32::from(255 - a);
            let luma = 2126 * flatten(r) + 7152 * flatten(g) + 722 * flatten(b);
            bitmap.pixels[(top + i / w) * WIDTH + left + i % w] = u8::from(luma >= 1_280_000);
        }
        reader.finish().map_err(|_| invalid())?;
        Ok(bitmap)
    }

    pub fn from_text(lines: &[String]) -> Result<Self> {
        if !(1..=8).contains(&lines.len())
            || lines.iter().any(|line| {
                line.trim().is_empty()
                    || line.len() > 512
                    || line
                        .chars()
                        .any(|c| terminal_control(c) || matches!(c, '\u{2028}' | '\u{2029}'))
            })
        {
            return Err(Failure::invalid("Use 1 to 8 nonblank text lines, each at most 512 UTF-8 bytes and free of control characters."));
        }
        let lines: Vec<Vec<_>> = lines
            .iter()
            .map(|line| line.trim().chars().map(glyph).collect())
            .collect();
        let widest = lines
            .iter()
            .map(|line| line.len() * 6 - 1)
            .max()
            .unwrap_or(0);
        let Some((scale, gap, total)) = (1..=12).rev().find_map(|scale| {
            let gap = 4.max(scale);
            let total = 7 * scale * lines.len() + gap * (lines.len() - 1);
            (total <= HEIGHT - 12 && widest * scale <= WIDTH - 12).then_some((scale, gap, total))
        }) else {
            return Err(Failure::new(
                "render_failed",
                "Text did not fit the canvas or had no visible glyphs.",
            ));
        };

        let mut bitmap = Self::white();
        let mut top = (HEIGHT - total) / 2;
        for line in &lines {
            let left = (WIDTH - (line.len() * 6 - 1) * scale) / 2;
            for (i, rows) in line.iter().enumerate() {
                for (y, row) in rows.iter().enumerate() {
                    for x in 0..5 {
                        if row & (16 >> x) != 0 {
                            for ry in 0..scale {
                                let start =
                                    (top + y * scale + ry) * WIDTH + left + (i * 6 + x) * scale;
                                bitmap.pixels[start..start + scale].fill(0);
                            }
                        }
                    }
                }
            }
            top += 7 * scale + gap;
        }
        Ok(bitmap)
    }
}

pub struct Job {
    pub bytes: Vec<u8>,
    hash: String,
}

impl Job {
    pub fn new(bitmap: Bitmap) -> Self {
        let bytes = bitmap.encode();
        let hash = sha256(&bytes);
        Self { bytes, hash }
    }

    pub fn fields(&self) -> crate::contract::Fields {
        fields(serde_json::json!({"job_bytes": self.bytes.len(), "sha256": self.hash}))
    }

    pub fn hash(&self) -> &str {
        &self.hash
    }
}

fn is_static_png(bytes: &[u8]) -> bool {
    if !bytes.starts_with(b"\x89PNG\r\n\x1a\n") || bytes.len() > PNG_LIMIT {
        return false;
    }
    let mut chunks = &bytes[8..];
    while chunks.len() >= 12 {
        let len = u32::from_be_bytes(chunks[..4].try_into().unwrap()) as usize;
        if len > chunks.len() - 12 || &chunks[4..8] == b"acTL" {
            return false;
        }
        let crc = chunks[4..8 + len].iter().fold(u32::MAX, |crc, b| {
            (0..8).fold(crc ^ u32::from(*b), |crc, _| {
                (crc >> 1) ^ if crc & 1 == 1 { 0xedb88320 } else { 0 }
            })
        });
        if (!crc).to_be_bytes() != chunks[8 + len..12 + len] {
            return false;
        }
        if &chunks[4..8] == b"IEND" {
            return len == 0 && chunks.len() == 12;
        }
        chunks = &chunks[12 + len..];
    }
    false
}

// A built-in five-column font keeps text rendering independent of installed fonts.
fn glyph(c: char) -> [u8; 7] {
    match c {
        'A' => [14, 17, 17, 31, 17, 17, 17],
        'B' => [30, 17, 17, 30, 17, 17, 30],
        'C' => [14, 17, 16, 16, 16, 17, 14],
        'D' => [30, 17, 17, 17, 17, 17, 30],
        'E' => [31, 16, 16, 30, 16, 16, 31],
        'F' => [31, 16, 16, 30, 16, 16, 16],
        'G' => [14, 17, 16, 23, 17, 17, 15],
        'H' => [17, 17, 17, 31, 17, 17, 17],
        'I' => [14, 4, 4, 4, 4, 4, 14],
        'J' => [7, 2, 2, 2, 2, 18, 12],
        'K' => [17, 18, 20, 24, 20, 18, 17],
        'L' => [16, 16, 16, 16, 16, 16, 31],
        'M' => [17, 27, 21, 21, 17, 17, 17],
        'N' => [17, 25, 21, 19, 17, 17, 17],
        'O' => [14, 17, 17, 17, 17, 17, 14],
        'P' => [30, 17, 17, 30, 16, 16, 16],
        'Q' => [14, 17, 17, 17, 21, 18, 13],
        'R' => [30, 17, 17, 30, 20, 18, 17],
        'S' => [15, 16, 16, 14, 1, 1, 30],
        'T' => [31, 4, 4, 4, 4, 4, 4],
        'U' => [17, 17, 17, 17, 17, 17, 14],
        'V' => [17, 17, 17, 17, 17, 10, 4],
        'W' => [17, 17, 17, 21, 21, 27, 17],
        'X' => [17, 17, 10, 4, 10, 17, 17],
        'Y' => [17, 17, 10, 4, 4, 4, 4],
        'Z' => [31, 1, 2, 4, 8, 16, 31],
        'a' => [0, 0, 14, 1, 15, 17, 15],
        'b' => [16, 16, 22, 25, 17, 17, 30],
        'c' => [0, 0, 14, 17, 16, 17, 14],
        'd' => [1, 1, 13, 19, 17, 17, 15],
        'e' => [0, 0, 14, 17, 31, 16, 14],
        'f' => [6, 9, 8, 28, 8, 8, 8],
        'g' => [0, 15, 17, 17, 15, 1, 14],
        'h' => [16, 16, 22, 25, 17, 17, 17],
        'i' => [4, 0, 12, 4, 4, 4, 14],
        'j' => [2, 0, 6, 2, 2, 18, 12],
        'k' => [16, 16, 18, 20, 24, 20, 18],
        'l' => [12, 4, 4, 4, 4, 4, 14],
        'm' => [0, 0, 26, 21, 21, 21, 21],
        'n' => [0, 0, 22, 25, 17, 17, 17],
        'o' => [0, 0, 14, 17, 17, 17, 14],
        'p' => [0, 0, 30, 17, 30, 16, 16],
        'q' => [0, 0, 15, 17, 15, 1, 1],
        'r' => [0, 0, 22, 25, 16, 16, 16],
        's' => [0, 0, 15, 16, 14, 1, 30],
        't' => [8, 8, 28, 8, 8, 9, 6],
        'u' => [0, 0, 17, 17, 17, 19, 13],
        'v' => [0, 0, 17, 17, 17, 10, 4],
        'w' => [0, 0, 17, 17, 21, 21, 10],
        'x' => [0, 0, 17, 10, 4, 10, 17],
        'y' => [0, 0, 17, 17, 15, 1, 14],
        'z' => [0, 0, 31, 2, 4, 8, 31],
        '0' => [14, 17, 19, 21, 25, 17, 14],
        '1' => [4, 12, 4, 4, 4, 4, 14],
        '2' => [14, 17, 1, 2, 4, 8, 31],
        '3' => [30, 1, 1, 14, 1, 1, 30],
        '4' => [2, 6, 10, 18, 31, 2, 2],
        '5' => [31, 16, 16, 30, 1, 1, 30],
        '6' => [14, 16, 16, 30, 17, 17, 14],
        '7' => [31, 1, 2, 4, 8, 8, 8],
        '8' => [14, 17, 17, 14, 17, 17, 14],
        '9' => [14, 17, 17, 15, 1, 1, 14],
        ' ' => [0; 7],
        '!' => [4, 4, 4, 4, 4, 0, 4],
        '"' => [10, 10, 10, 0, 0, 0, 0],
        '#' => [10, 10, 31, 10, 31, 10, 10],
        '$' => [4, 15, 20, 14, 5, 30, 4],
        '%' => [25, 26, 2, 4, 8, 11, 19],
        '&' => [12, 18, 20, 8, 21, 18, 13],
        '\'' => [4, 4, 8, 0, 0, 0, 0],
        '(' => [2, 4, 8, 8, 8, 4, 2],
        ')' => [8, 4, 2, 2, 2, 4, 8],
        '*' => [0, 21, 14, 31, 14, 21, 0],
        '+' => [0, 4, 4, 31, 4, 4, 0],
        ',' => [0, 0, 0, 0, 0, 4, 8],
        '-' => [0, 0, 0, 31, 0, 0, 0],
        '.' => [0, 0, 0, 0, 0, 0, 4],
        '/' => [1, 1, 2, 4, 8, 16, 16],
        ':' => [0, 0, 4, 0, 0, 4, 0],
        ';' => [0, 0, 4, 0, 0, 4, 8],
        '<' => [2, 4, 8, 16, 8, 4, 2],
        '=' => [0, 0, 31, 0, 31, 0, 0],
        '>' => [8, 4, 2, 1, 2, 4, 8],
        '?' => [14, 17, 1, 2, 4, 0, 4],
        '@' => [14, 17, 23, 21, 23, 16, 14],
        '[' => [14, 8, 8, 8, 8, 8, 14],
        '\\' => [16, 16, 8, 4, 2, 1, 1],
        ']' => [14, 2, 2, 2, 2, 2, 14],
        '^' => [4, 10, 17, 0, 0, 0, 0],
        '_' => [0, 0, 0, 0, 0, 0, 31],
        '`' => [8, 4, 0, 0, 0, 0, 0],
        '{' => [3, 4, 4, 8, 4, 4, 3],
        '|' => [4; 7],
        '}' => [24, 4, 4, 2, 4, 4, 24],
        '~' => [0, 0, 9, 22, 0, 0, 0],
        c if c.is_whitespace() => [0; 7],
        _ => [31, 17, 21, 17, 21, 17, 31],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_pixels_and_png_encode_to_the_same_golden_job() {
        let packed = include_bytes!("../../contract/fixtures/label.bits");
        let expected = include_bytes!("../../contract/fixtures/label.p21");
        let pixels = (0..WIDTH * HEIGHT)
            .map(|i| (packed[i / 8] >> (7 - i % 8)) & 1)
            .collect();
        let bitmap = Bitmap { pixels };
        assert_eq!(bitmap.encode(), expected);
        let png = include_bytes!("../../contract/fixtures/label.png");
        assert_eq!(Bitmap::from_png(png).unwrap().pixels, bitmap.pixels);
        assert_eq!(
            Bitmap::from_png(&bitmap.preview().unwrap()).unwrap().pixels,
            bitmap.pixels
        );
    }

    #[test]
    fn rejects_crc_damage_and_trailing_data() {
        let mut png = include_bytes!("../../contract/fixtures/label.png").to_vec();
        png.push(0);
        assert_eq!(Bitmap::from_png(&png).err().unwrap().code, "png_invalid");
        png.pop();
        let last = png.len() - 1;
        png[last] ^= 1;
        assert_eq!(Bitmap::from_png(&png).err().unwrap().code, "png_invalid");
    }

    #[test]
    fn text_has_ink_inside_margins_and_checks_fit() {
        let bitmap = Bitmap::from_text(&["Centered".into(), "Second line".into()]).unwrap();
        assert!(bitmap.pixels.contains(&0));
        assert!(bitmap.pixels.iter().enumerate().all(|(i, p)| *p == 1
            || ((6..WIDTH - 6).contains(&(i % WIDTH)) && (6..HEIGHT - 6).contains(&(i / WIDTH)))));
        assert_eq!(
            Bitmap::from_text(&["W".repeat(400)]).err().unwrap().code,
            "render_failed"
        );
    }

    #[test]
    fn glyph_maps_whitespace_known_and_unknown_characters() {
        assert_eq!(glyph(' '), [0; 7]);
        assert_eq!(glyph('\n'), [0; 7]);
        assert_eq!(glyph('A'), [14, 17, 17, 31, 17, 17, 17]);
        assert_eq!(glyph('🙂'), [31, 17, 21, 17, 21, 17, 31]);
    }

    #[test]
    fn from_text_rejects_blank_input_and_blank_lines() {
        assert_eq!(Bitmap::from_text(&[]).err().unwrap().code, "invalid_request");
        assert_eq!(
            Bitmap::from_text(&["   ".into()]).err().unwrap().code,
            "invalid_request"
        );
    }

    #[test]
    fn from_text_rejects_more_than_eight_lines() {
        let lines = vec!["A".to_string(); 9];
        assert_eq!(
            Bitmap::from_text(&lines).err().unwrap().code,
            "invalid_request"
        );
    }

    #[test]
    fn encode_has_expected_layout_for_white_bitmap() {
        let bitmap = Bitmap::white();
        let encoded = bitmap.encode();
        let payload = &encoded[HEADER.len()..encoded.len() - TRAILER.len()];
        assert!(encoded.starts_with(HEADER));
        assert!(encoded.ends_with(TRAILER));
        assert_eq!(payload.len(), WIDTH * (HEIGHT / 8));
        assert!(payload.iter().all(|byte| *byte == 0xff));
    }

    #[test]
    fn preview_round_trip_preserves_text_bitmap() {
        let bitmap = Bitmap::from_text(&["Edge case".into()]).unwrap();
        let preview = bitmap.preview().unwrap();
        let decoded = Bitmap::from_png(&preview).unwrap();
        assert_eq!(decoded.pixels, bitmap.pixels);
    }

    #[test]
    fn static_png_check_rejects_animated_chunk_marker() {
        fn crc32(bytes: &[u8]) -> u32 {
            let crc = bytes.iter().fold(u32::MAX, |crc, byte| {
                (0..8).fold(crc ^ u32::from(*byte), |crc, _| {
                    (crc >> 1) ^ if crc & 1 == 1 { 3_988_292_384 } else { 0 }
                })
            });
            !crc
        }

        let fixture = include_bytes!("../../contract/fixtures/label.png").to_vec();
        assert!(is_static_png(&fixture));

        let ihdr_len = u32::from_be_bytes(fixture[8..12].try_into().unwrap()) as usize;
        let insert_at = 8 + 12 + ihdr_len;

        let mut chunk = Vec::new();
        let chunk_type = *b"acTL";
        let chunk_data = [2_u32.to_be_bytes(), 0_u32.to_be_bytes()].concat();
        chunk.extend_from_slice(&8_u32.to_be_bytes());
        chunk.extend_from_slice(&chunk_type);
        chunk.extend_from_slice(&chunk_data);
        chunk.extend_from_slice(&crc32(&[chunk_type.as_slice(), chunk_data.as_slice()].concat()).to_be_bytes());

        let mut animated = fixture;
        animated.splice(insert_at..insert_at, chunk);

        assert!(!is_static_png(&animated));
    }
}
