use super::*;
use std::time::{Duration, Instant};

const BLACK: u32 = 0x0000_00ff;

fn call(
    tex: &[u8],
    display: bool,
    size: f32,
    scale: f32,
    color: u32,
    max_width: u32,
) -> (i32, Picture) {
    let mut out = Picture::EMPTY;
    let status = unsafe {
        zatrix_math_render(
            tex.as_ptr(),
            tex.len(),
            display,
            size,
            scale,
            color,
            max_width,
            &mut out,
        )
    };
    assert_eq!(status == Status::Ok as i32, !out.pixels.is_null());
    (status, out)
}

struct Seen {
    width: u32,
    height: u32,
    baseline: f32,
    pixels: Vec<u8>,
}

fn draw(tex: &str, display: bool, color: u32) -> Seen {
    let (status, out) = call(tex.as_bytes(), display, 16.0, 2.0, color, 2048);
    assert_eq!(status, Status::Ok as i32, "{tex}");
    assert_eq!(out.len, out.width as usize * out.height as usize * 4);
    let pixels = unsafe { std::slice::from_raw_parts(out.pixels, out.len) }.to_vec();
    assert!(
        pixels.chunks_exact(4).any(|p| p[3] > 100),
        "nothing drawn: {tex}"
    );
    // Premultiplied.
    assert!(
        pixels
            .chunks_exact(4)
            .all(|p| p[..3].iter().all(|part| *part <= p[3]))
    );
    unsafe { zatrix_math_free(out.pixels, out.len) };
    Seen {
        width: out.width,
        height: out.height,
        baseline: out.baseline_px,
        pixels,
    }
}

fn refuse(tex: &str) -> i32 {
    let (status, _) = call(tex.as_bytes(), true, 16.0, 2.0, BLACK, 2048);
    status
}

#[test]
fn draws_what_people_write() {
    let line = draw("x", false, BLACK);
    assert!(line.baseline > 0.0 && line.baseline <= line.height as f32);
    for tex in [
        r"\frac{a+b}{c}",
        r"\begin{pmatrix} a & b \\ c & d \end{pmatrix}",
        r"\begin{cases} 1 & x > 0 \\ 0 & \text{otherwise, or so} \end{cases}",
        r"\int_0^\infty e^{-x^2}\,dx",
        r"\sum_{n=1}^{N} \frac{1}{n^2}",
        r"\begin{aligned} a &= b \\ &= c \end{aligned}",
    ] {
        for display in [false, true] {
            assert!(draw(tex, display, BLACK).height > line.height, "{tex}");
        }
    }
    for tex in [
        r"\sqrt{x^2+1}",
        r"\alpha\beta\Gamma\Omega",
        r"\mathbb{R}\subset\mathbb{C}",
        r"\hat{x}\to\vec{y}",
        "a~b",
    ] {
        draw(tex, false, BLACK);
    }
}

#[test]
fn display_style_is_larger_and_a_fraction_reaches_below_the_line() {
    let inline = draw(r"\frac{a}{b}", false, BLACK);
    let display = draw(r"\frac{a}{b}", true, BLACK);
    assert!(display.height > inline.height && display.width > inline.width);
    assert!(inline.height as f32 - inline.baseline > 6.0);
}

#[test]
fn has_the_color_that_was_asked_for_as_bgra() {
    let red = draw("x", false, 0xff00_00ff);
    assert!(
        red.pixels
            .chunks_exact(4)
            .all(|p| p[0] == 0 && p[1] == 0 && p[2] == p[3])
    );
    let half = draw(r"\rule{1em}{1em}", false, 0x0000_ff80);
    assert!(half.pixels.chunks_exact(4).any(|p| p == [128, 0, 0, 128]));
}

#[test]
fn refuses_what_it_does_not_know() {
    for tex in [
        r"\nosuchmacro{x}",
        "{",
        r"\frac{a}",
        "",
        " ",
        r"\begin{matrix}",
        r"\end{x}",
    ] {
        assert_eq!(refuse(tex), Status::Unsupported as i32, "{tex}");
    }
    // Only fonts of the system have these.
    for tex in ["\\text{日本}", "\\text{🎉}"] {
        assert_eq!(refuse(tex), Status::Unsupported as i32, "{tex}");
    }
}

#[test]
fn refuses_bad_arguments() {
    let invalid = Status::InvalidArgument as i32;
    for (size, scale, width) in [
        (0.0, 1.0, 100),
        (-1.0, -20.0, 100),
        (f32::NAN, 1.0, 100),
        (16.0, f32::INFINITY, 100),
        (16.0, 1000.0, 100),
        (16.0, 1.0, 0),
        (16.0, 1.0, u32::MAX),
    ] {
        assert_eq!(call(b"x", false, size, scale, BLACK, width).0, invalid);
    }
    assert_eq!(call(b"\xff\xfe", false, 16.0, 1.0, BLACK, 100).0, invalid);
    unsafe {
        let mut out = Picture::EMPTY;
        assert_eq!(
            zatrix_math_render(std::ptr::null(), 0, false, 16.0, 1.0, BLACK, 100, &mut out),
            invalid
        );
        assert_eq!(
            zatrix_math_render(
                b"x".as_ptr(),
                1,
                false,
                16.0,
                1.0,
                BLACK,
                100,
                std::ptr::null_mut()
            ),
            invalid
        );
        zatrix_math_free(std::ptr::null_mut(), 0);
    }
}

#[test]
fn the_size_has_limits() {
    let large = Status::TooLarge as i32;
    assert_eq!(refuse(&"x".repeat(MAX_TEX + 1)), large);
    assert_eq!(refuse(r"\rule{1000em}{1000em}"), large);
    assert_eq!(refuse(r"\rule{1em}{100000em}"), large);
    assert_eq!(call(b"x+y+z", false, 16.0, 1.0, BLACK, 20).0, large);
    let (status, out) = call(b"x+y+z", false, 16.0, 1.0, BLACK, 100);
    assert!(status == 0 && out.width <= 100);
    unsafe { zatrix_math_free(out.pixels, out.len) };
}

#[test]
fn decoded_pictures_keep_the_limits() {
    assert!(is_sound(10, 20, 800, 10));
    for (width, height, len, max_width) in [
        (0, 20, 0, 10),
        (10, 0, 0, 10),
        (11, 20, 880, 10),
        (10, 20, 799, 10),
        (10, 20, 804, 10),
        (1, MAX_SIDE + 1, 4 * (MAX_SIDE as usize + 1), 10),
        (2048, 2048, 2048 * 2048 * 4, 2048),
    ] {
        assert!(!is_sound(width, height, len, max_width), "{width}x{height}");
    }
}

#[test]
fn the_baseline_stays_in_the_picture() {
    for tex in [
        r"\raisebox{-3em}{x}",
        r"\raisebox{3em}{x}",
        r"\raisebox{-3em}{$\frac{a}{b}$}",
        r"\rule[-3em]{1em}{1em}",
        r"\rule[3em]{1em}{1em}",
    ] {
        let (status, out) = call(tex.as_bytes(), false, 16.0, 2.0, BLACK, 2048);
        assert_eq!(status, Status::Ok as i32, "{tex}");
        let baseline = out.baseline_px;
        unsafe { zatrix_math_free(out.pixels, out.len) };
        assert!(
            (0.0..=out.height as f32).contains(&baseline),
            "{tex}: {baseline} of {}",
            out.height
        );
    }
}

/// Not a stack overflow either, which nothing could catch.
#[test]
fn hostile_sources_end_soon() {
    let nested = |open: &str, close: &str| {
        let n = MAX_TEX / (open.len() + close.len());
        open.repeat(n) + &close.repeat(n)
    };
    for tex in [
        nested("{", "}"),
        nested(r"\sqrt{", "}"),
        nested(r"\frac{", "}{}"),
        nested(r"\left(", r"\right)"),
        nested(r"\begin{matrix}", r"\end{matrix}"),
        "x^{".repeat(1000),
        r"\def\a{\a\a}\a".into(),
        r"\def\a{xxxxxxxxxx}\def\b{\a\a\a\a\a\a\a\a\a\a}\def\c{\b\b\b\b\b\b\b\b\b\b}\def\d{\c\c\c\c\c\c\c\c\c\c}\d\d\d\d".into(),
        r"\begin{array}{:c:}\rule{1em}{1000000em}\end{array}".into(),
        "&".repeat(4000),
        r"\\".repeat(2000),
        "x".repeat(MAX_TEX),
        r"\Huge\int".repeat(450),
        r"\mathllap{\rule{1000000em}{1em}}x".into(),
        r"\raisebox{-1000000em}{x}".into(),
    ] {
        let start = Instant::now();
        refuse(&tex);
        assert!(start.elapsed() < Duration::from_secs(5), "{:?} for {}", start.elapsed(), &tex[..tex.len().min(40)]);
    }
}
