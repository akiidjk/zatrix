//! LaTeX formulas as pictures, drawn by RaTeX with the KaTeX fonts, which are part of this library.
//! Nothing is read from the disk and nothing is logged.
use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::HashMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{Ordering, compiler_fence};

use ab_glyph::{Font, FontVec};
use ratex_font::{FontId, katex_ttf_glyph_char};
use ratex_layout::LayoutOptions;
use ratex_types::color::Color;
use ratex_types::display_item::{DisplayItem, DisplayList};
use ratex_types::math_style::MathStyle;

/// Wipes what it frees, as the app does with pictures of messages.
struct Wiping;

unsafe impl GlobalAlloc for Wiping {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        unsafe { System.alloc_zeroed(layout) }
    }

    // `realloc` allocates, copies and ends here too.
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe {
            // Volatile, or the compiler may leave it out.
            for i in 0..layout.size() {
                ptr.add(i).write_volatile(0);
            }
            compiler_fence(Ordering::SeqCst);
            System.dealloc(ptr, layout)
        }
    }
}

#[global_allocator]
static ALLOCATOR: Wiping = Wiping;

/// Longer sources are refused.
pub const MAX_TEX: usize = 4 * 1024;
pub const MAX_SIDE: u32 = 4096;
/// 4 MiB of pixels.
pub const MAX_PIXELS: u64 = 1024 * 1024;
/// Around the formula, as slanted letters reach out of their boxes.
const PADDING: u32 = 2;

/// Mirrored by `src/client/MathRender.zig`.
#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Ok = 0,
    InvalidArgument = 1,
    /// Not LaTeX that RaTeX knows, or a sign that the fonts lack.
    Unsupported = 2,
    TooLarge = 3,
    Panic = 4,
}

/// Rows from the top without gaps, in premultiplied BGRA.
#[repr(C)]
#[derive(Debug)]
pub struct Picture {
    pub pixels: *mut u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
    /// From the top of the picture down to the line that the text stands on.
    pub baseline_px: f32,
}

impl Picture {
    const EMPTY: Self = Self {
        pixels: std::ptr::null_mut(),
        len: 0,
        width: 0,
        height: 0,
        baseline_px: 0.0,
    };
}

/// Draws a formula. `color_rgba` is `0xRRGGBBAA`. Can be called from many threads.
///
/// # Safety
/// `tex` points to `tex_len` bytes, and `out` to a `Picture`, which is overwritten. If this returns
/// `Status::Ok`, the pixels go back through `zatrix_math_free`. Otherwise there are none.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zatrix_math_render(
    tex: *const u8,
    tex_len: usize,
    display: bool,
    font_size_px: f32,
    scale: f32,
    color_rgba: u32,
    max_width_px: u32,
    out: *mut Picture,
) -> i32 {
    if out.is_null() {
        return Status::InvalidArgument as i32;
    }
    unsafe { out.write(Picture::EMPTY) };
    if tex.is_null() {
        return Status::InvalidArgument as i32;
    }
    if tex_len > MAX_TEX {
        return Status::TooLarge as i32;
    }
    // The message of a panic can quote the formula. This library has a Rust runtime of its own, so the
    // hook is for nobody else.
    #[cfg(not(test))]
    {
        static QUIET: std::sync::Once = std::sync::Once::new();
        QUIET.call_once(|| std::panic::set_hook(Box::new(|_| {})));
    }
    let bytes = unsafe { std::slice::from_raw_parts(tex, tex_len) };
    let drawn = catch_unwind(AssertUnwindSafe(|| {
        render(
            bytes,
            display,
            font_size_px,
            scale,
            color_rgba,
            max_width_px,
        )
    }));
    match drawn {
        Ok(Ok(drawn)) => {
            let pixels = Box::leak(drawn.bgra.into_boxed_slice());
            unsafe {
                out.write(Picture {
                    pixels: pixels.as_mut_ptr(),
                    len: pixels.len(),
                    width: drawn.width,
                    height: drawn.height,
                    baseline_px: drawn.baseline,
                })
            };
            Status::Ok as i32
        }
        Ok(Err(status)) => status as i32,
        Err(_) => Status::Panic as i32,
    }
}

/// Wipes and frees what `zatrix_math_render` returned. Null does nothing.
///
/// # Safety
/// `pixels` and `len` are those of one picture, which is not used any more.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zatrix_math_free(pixels: *mut u8, len: usize) {
    if pixels.is_null() {
        return;
    }
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(pixels, len)) });
}

struct Drawn {
    bgra: Vec<u8>,
    width: u32,
    height: u32,
    baseline: f32,
}

fn render(
    tex: &[u8],
    display: bool,
    font_size: f32,
    scale: f32,
    rgba: u32,
    max_width: u32,
) -> Result<Drawn, Status> {
    let em = font_size * scale;
    // Also false for what is no number.
    if !(font_size > 0.0 && scale > 0.0 && (1.0..=512.0).contains(&em))
        || !(1..=MAX_SIDE).contains(&max_width)
    {
        return Err(Status::InvalidArgument);
    }
    let tex = std::str::from_utf8(tex).map_err(|_| Status::InvalidArgument)?;
    let nodes = ratex_parser::parse(tex).map_err(|_| Status::Unsupported)?;
    let [r, g, b, a] = rgba.to_be_bytes().map(|part| f32::from(part) / 255.0);
    let options = LayoutOptions {
        style: if display {
            MathStyle::Display
        } else {
            MathStyle::Text
        },
        color: Color { r, g, b, a },
        ..LayoutOptions::default()
    };
    let boxes = ratex_layout::layout(&nodes, &options);
    ratex_layout::validate_layout(&boxes).map_err(|_| Status::TooLarge)?;
    let mut list = ratex_layout::to_display_list(&boxes);

    let side = |ems: f64| (ems * f64::from(em)).ceil() + f64::from(2 * PADDING);
    let (width, height) = (side(list.width), side(list.height + list.depth));
    if !(list.width > 0.0 && list.height + list.depth > 0.0) {
        return Err(Status::Unsupported);
    }
    if !(width <= f64::from(max_width)
        && height <= f64::from(MAX_SIDE)
        && width * height <= MAX_PIXELS as f64)
    {
        return Err(Status::TooLarge);
    }
    keep_embedded_glyphs(&mut list)?;

    // ponytail: RaTeX gives only PNG, so the pixels take a way through it. Take them directly once it lets us.
    let encoded = ratex_render::render_to_png(
        &list,
        &ratex_render::RenderOptions {
            font_size: em,
            padding: PADDING as f32,
            background_color: Color {
                r: 0.0,
                g: 0.0,
                b: 0.0,
                a: 0.0,
            },
            ..Default::default()
        },
    )
    .map_err(|_| Status::Unsupported)?;
    let mut reader = png::Decoder::new(encoded.as_slice())
        .read_info()
        .map_err(|_| Status::Unsupported)?;
    let mut bgra = vec![0; reader.output_buffer_size()];
    let info = reader
        .next_frame(&mut bgra)
        .map_err(|_| Status::Unsupported)?;
    if (info.color_type, info.bit_depth) != (png::ColorType::Rgba, png::BitDepth::Eight) {
        return Err(Status::Unsupported);
    }
    bgra.truncate(info.buffer_size());
    if !is_sound(info.width, info.height, bgra.len(), max_width) {
        return Err(Status::TooLarge);
    }
    let baseline = (list.height * f64::from(em)) as f32 + PADDING as f32;
    if !baseline.is_finite() {
        return Err(Status::Unsupported);
    }
    for pixel in bgra.chunks_exact_mut(4) {
        let alpha = u32::from(pixel[3]);
        let part = |value: u8| ((u32::from(value) * alpha + 127) / 255) as u8;
        (pixel[0], pixel[1], pixel[2]) = (part(pixel[2]), part(pixel[1]), part(pixel[0]));
    }
    Ok(Drawn {
        bgra,
        width: info.width,
        height: info.height,
        baseline: baseline.clamp(0.0, info.height as f32),
    })
}

/// Whether what came out of the PNG keeps the limits, whatever was planned.
fn is_sound(width: u32, height: u32, len: usize, max_width: u32) -> bool {
    (1..=max_width).contains(&width)
        && (1..=MAX_SIDE).contains(&height)
        && u64::from(width) * u64::from(height) <= MAX_PIXELS
        && len == width as usize * height as usize * 4
}

/// For a sign that the KaTeX fonts lack, RaTeX reads fonts of the system from the disk, and it looks
/// there for blanks too. So blanks are left out, and a formula with such a sign is refused.
fn keep_embedded_glyphs(list: &mut DisplayList) -> Result<(), Status> {
    let id_of = |name: &str| FontId::parse(name).unwrap_or(FontId::MainRegular);
    let is_foreign = |id| {
        matches!(
            id,
            FontId::CjkRegular | FontId::CjkFallback | FontId::EmojiFallback
        )
    };
    if list
        .items
        .iter()
        .any(|item| matches!(item, DisplayItem::GlyphPath { font, .. } if is_foreign(id_of(font))))
    {
        return Err(Status::Unsupported);
    }
    let loaded = ratex_font_loader::load_fonts_for_items_parsed("", &list.items)
        .map_err(|_| Status::Unsupported)?;
    let fonts: HashMap<FontId, &FontVec> = loaded.iter().map(|(id, font)| (*id, font)).collect();
    let mut is_known = true;
    list.items.retain(|item| {
        let DisplayItem::GlyphPath {
            font, char_code, ..
        } = item
        else {
            return true;
        };
        let id = id_of(font);
        let ch = katex_ttf_glyph_char(id, *char_code);
        let Some(font) = fonts.get(&id) else {
            is_known = false;
            return false;
        };
        let glyph = font.glyph_id(ch);
        let has_shape = glyph.0 != 0
            && font
                .outline(glyph)
                .is_some_and(|outline| !outline.curves.is_empty());
        is_known &= has_shape || ch.is_whitespace() || glyph.0 != 0;
        has_shape
    });
    if is_known {
        Ok(())
    } else {
        Err(Status::Unsupported)
    }
}

#[cfg(test)]
mod tests;
