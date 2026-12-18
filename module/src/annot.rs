//! Reading and writing the text-markup annotations of a PDF, for
//! documents-highlight.el. This is the C program of documents-enhance
//! (`documents-highlight.c`) on the mupdf crate, in the module: no second
//! binary, no MuPDF development packages.
//!
//! A JSON request, a JSON answer. Pages count from 1 and a rectangle is
//! `[x0, y0, x1, y1]` in points from the top left of the page. Changes are
//! appended to the file (an incremental save): what it held stays.

use mupdf::pdf::{PdfAnnotation, PdfAnnotationType, PdfDocument, PdfPage, PdfWriteOptions};
use mupdf::pdf::document::Encryption;
use mupdf::color::AnnotationColor;
use mupdf::{Matrix, Point, Quad, Rect};
use serde_json::{Value, json};

type Failure = String;

fn failed<E: std::fmt::Display>(e: E) -> Failure {
    e.to_string()
}

fn field<'a>(object: &'a Value, name: &str) -> Result<&'a Value, Failure> {
    object.get(name).ok_or_else(|| format!("The request has no \"{name}\""))
}

fn string_field<'a>(object: &'a Value, name: &str) -> Result<&'a str, Failure> {
    field(object, name)?.as_str().ok_or_else(|| format!("\"{name}\" is not a string"))
}

fn int_field(object: &Value, name: &str) -> Result<i32, Failure> {
    field(object, name)?.as_i64().and_then(|n| i32::try_from(n).ok()).ok_or_else(|| format!("\"{name}\" is not a number"))
}

#[expect(clippy::cast_possible_truncation, reason = "page coordinates")]
fn number_at(array: &Value, i: usize) -> Result<f32, Failure> {
    array.get(i).and_then(Value::as_f64).map(|n| n as f32).ok_or_else(|| "A number is missing".to_owned())
}

fn is_markup(kind: PdfAnnotationType) -> bool {
    matches!(kind, PdfAnnotationType::Highlight | PdfAnnotationType::Underline | PdfAnnotationType::StrikeOut | PdfAnnotationType::Squiggly)
}

fn kind_named(name: &str) -> Result<PdfAnnotationType, Failure> {
    Ok(match name {
        "highlight" => PdfAnnotationType::Highlight,
        "underline" => PdfAnnotationType::Underline,
        "strikeout" => PdfAnnotationType::StrikeOut,
        "squiggly" => PdfAnnotationType::Squiggly,
        other => return Err(format!("Unknown kind {other}")),
    })
}

fn bounding(quad: &Quad) -> [f64; 4] {
    let xs = [quad.ul.x, quad.ur.x, quad.ll.x, quad.lr.x];
    let ys = [quad.ul.y, quad.ur.y, quad.ll.y, quad.lr.y];
    let low = |v: [f32; 4]| f64::from(v.into_iter().fold(f32::INFINITY, f32::min));
    let high = |v: [f32; 4]| f64::from(v.into_iter().fold(f32::NEG_INFINITY, f32::max));
    [low(xs), low(ys), high(xs), high(ys)]
}

fn list_page(page: &PdfPage, number: usize, all: &mut Vec<Value>) -> Result<(), Failure> {
    for annot in page.annotations() {
        if annot.r#type().map_err(failed)? != PdfAnnotationType::Highlight {
            continue;
        }
        let quads = annot.quads().map_err(failed)?;
        let rects: Vec<[f64; 4]> = if quads.is_empty() {
            let r = annot.bounds().map_err(failed)?;
            vec![[f64::from(r.x0), f64::from(r.y0), f64::from(r.x1), f64::from(r.y1)]]
        } else {
            quads.iter().map(bounding).collect()
        };
        all.push(json!({
            "page": number + 1,
            "id": annot.xref().map_err(failed)?,
            "rects": rects,
            "contents": annot.contents().map_err(failed)?.unwrap_or(""),
        }));
    }
    Ok(())
}

fn load_page(doc: &PdfDocument, number: i32) -> Result<PdfPage, Failure> {
    if number < 1 || number > doc.page_count().map_err(failed)? {
        return Err(format!("There is no page {number}"));
    }
    doc.load_pdf_page(number - 1).map_err(failed)
}

fn find(page: &PdfPage, xref: i32) -> Result<PdfAnnotation, Failure> {
    for annot in page.annotations() {
        if is_markup(annot.r#type().map_err(failed)?) && annot.xref().map_err(failed)? == xref {
            return Ok(annot);
        }
    }
    Err("That highlight is no longer in the file".to_owned())
}

/// The matrix from the page unrotated to the page as shown.
fn rotation(page: &PdfPage) -> Result<Matrix, Failure> {
    let turn = page.rotation().map_err(failed)?;
    let shown = page.bounds().map_err(failed)?;
    let (w, h) = (shown.x1 - shown.x0, shown.y1 - shown.y0);
    Ok(match ((turn % 360) + 360) % 360 {
        90 => Matrix::new(0.0, 1.0, -1.0, 0.0, w, 0.0),
        180 => Matrix::new(-1.0, 0.0, 0.0, -1.0, w, h),
        270 => Matrix::new(0.0, -1.0, 1.0, 0.0, 0.0, h),
        _ => Matrix::IDENTITY,
    })
}

fn move_point(m: &Matrix, p: Point) -> Point {
    let (x, y) = m.transform_xy(p.x, p.y);
    Point::new(x, y)
}

fn add_markup(page: &mut PdfPage, passage: &Value, kind: PdfAnnotationType, color: AnnotationColor, author: &str) -> Result<(), Failure> {
    let rects = field(passage, "rects")?.as_array().ok_or("\"rects\" is not a list")?;
    let contents = string_field(passage, "contents")?;
    if rects.is_empty() {
        return Err("Nothing to mark".to_owned());
    }
    let turn = rotation(page)?;
    let back = turn.invert().ok_or("The page's rotation cannot be undone")?;
    let mut quads = Vec::with_capacity(rects.len());
    for r in rects {
        let shown = Rect::new(number_at(r, 0)?, number_at(r, 1)?, number_at(r, 2)?, number_at(r, 3)?);
        let flat = shown.transform(&back);
        // Corners are named as on the unrotated page, so the text's direction
        // is kept on a turned one.
        let quad = Quad { ul: Point::new(flat.x0, flat.y0), ur: Point::new(flat.x1, flat.y0), ll: Point::new(flat.x0, flat.y1), lr: Point::new(flat.x1, flat.y1) };
        quads.push(Quad { ul: move_point(&turn, quad.ul), ur: move_point(&turn, quad.ur), ll: move_point(&turn, quad.ll), lr: move_point(&turn, quad.lr) });
    }
    let mut annot = page.create_annotation(kind).map_err(failed)?;
    annot.set_quad_points(quads).map_err(failed)?;
    annot.set_color(color).map_err(failed)?;
    annot.set_author(author).map_err(failed)?;
    annot.set_contents(contents).map_err(failed)?;
    annot.update().map_err(failed)?;
    Ok(())
}

fn change(doc: &PdfDocument, op: &str, request: &Value) -> Result<(), Failure> {
    match op {
        "add" => {
            let rgb = field(request, "color")?;
            let color = AnnotationColor::Rgb { red: number_at(rgb, 0)?, green: number_at(rgb, 1)?, blue: number_at(rgb, 2)? };
            let author = string_field(request, "author")?;
            let kind = request.get("kind").and_then(Value::as_str).map_or(Ok(PdfAnnotationType::Highlight), kind_named)?;
            for passage in field(request, "passages")?.as_array().ok_or("\"passages\" is not a list")? {
                let mut page = load_page(doc, int_field(passage, "page")?)?;
                add_markup(&mut page, passage, kind, color, author)?;
            }
        }
        "delete" => {
            for target in field(request, "targets")?.as_array().ok_or("\"targets\" is not a list")? {
                let mut page = load_page(doc, int_field(target, "page")?)?;
                let annot = find(&page, int_field(target, "id")?)?;
                page.delete_annotation(annot).map_err(failed)?;
            }
        }
        "edit" => {
            let page = load_page(doc, int_field(request, "page")?)?;
            let mut annot = find(&page, int_field(request, "id")?)?;
            annot.set_contents(string_field(request, "contents")?).map_err(failed)?;
            annot.update().map_err(failed)?;
        }
        other => return Err(format!("Unknown operation {other}")),
    }
    Ok(())
}

fn serve(request: &Value) -> Result<Value, Failure> {
    let file = string_field(request, "file")?;
    let op = string_field(request, "op")?;
    let mut doc = PdfDocument::open(file).map_err(|_| "Only a PDF can be highlighted".to_owned())?;
    if doc.needs_password().map_err(failed)? {
        let password = request.get("password").and_then(Value::as_str).unwrap_or("");
        if !doc.authenticate(password).map_err(failed)? {
            return Err("The password does not open the file".to_owned());
        }
    }
    if op == "list" {
        let mut all = Vec::new();
        for number in 0..usize::try_from(doc.page_count().map_err(failed)?).unwrap_or(0) {
            let page = doc.load_pdf_page(i32::try_from(number).map_err(failed)?).map_err(failed)?;
            list_page(&page, number, &mut all)?;
        }
        return Ok(json!({ "highlights": all }));
    }
    if !doc.can_be_saved_incrementally() {
        return Err("The file is damaged and cannot be added to; repair a copy of it first".to_owned());
    }
    change(&doc, op, request)?;
    let mut options = PdfWriteOptions::default();
    options.set_incremental(true).set_encryption(Encryption::Keep);
    doc.save_with_options(file, options).map_err(failed)?;
    Ok(json!({ "ok": true }))
}

/// The answer to a JSON request, as JSON: `{"error": ...}` when it fails.
#[must_use]
pub fn answer(request: &str) -> String {
    let parsed: Result<Value, _> = serde_json::from_str(request);
    let result = parsed.map_err(|_| "The request is not JSON".to_owned()).and_then(|r| serve(&r));
    result.unwrap_or_else(|error| json!({ "error": error })).to_string()
}
