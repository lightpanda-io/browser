// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

mod prescan;
mod sink;
mod types;
mod url;
mod xml;

use std::cell::{Cell, RefCell};
use std::os::raw::{c_uchar, c_void};
use types::*;

use encoding_rs::Encoding;
use html5ever::driver::parse_fragment_for_element;
use html5ever::interface::tree_builder::QuirksMode;
use html5ever::tendril::{StrTendril, TendrilSink};
use html5ever::tokenizer::{BufferQueue, Tokenizer};
use html5ever::tree_builder::TreeBuilder;
use html5ever::{ns, parse_document, LocalName, ParseOpts, Parser, QualName, TokenizerResult};

#[no_mangle]
pub extern "C" fn html5ever_parse_document(
    html: *mut c_uchar,
    len: usize,
    document: Ref,
    ctx: Ref,
    create_element_callback: CreateElementCallback,
    append_callback: AppendCallback,
    parse_error_callback: ParseErrorCallback,
    pop_callback: PopCallback,
    create_comment_callback: CreateCommentCallback,
    create_processing_instruction: CreateProcessingInstruction,
    append_doctype_to_document: AppendDoctypeToDocumentCallback,
    add_attrs_if_missing_callback: AddAttrsIfMissingCallback,
    get_template_contents_callback: GetTemplateContentsCallback,
    remove_from_parent_callback: RemoveFromParentCallback,
    reparent_children_callback: ReparentChildrenCallback,
    append_before_sibling_callback: AppendBeforeSiblingCallback,
    append_based_on_parent_node_callback: AppendBasedOnParentNodeCallback,
    attach_declarative_shadow_callback: AttachDeclarativeShadowCallback,
    allow_declarative_shadow: bool,
) -> () {
    if html.is_null() || len == 0 {
        return ();
    }

    let arena = typed_arena::Arena::new();

    let sink = sink::Sink {
        ctx: ctx,
        arena: &arena,
        document: document,
        quirks_mode: Cell::new(QuirksMode::NoQuirks),
        pop_callback: pop_callback,
        append_callback: append_callback,
        parse_error_callback: parse_error_callback,
        create_element_callback: create_element_callback,
        create_comment_callback: create_comment_callback,
        create_processing_instruction: create_processing_instruction,
        append_doctype_to_document: append_doctype_to_document,
        add_attrs_if_missing_callback: add_attrs_if_missing_callback,
        get_template_contents_callback: get_template_contents_callback,
        remove_from_parent_callback: remove_from_parent_callback,
        reparent_children_callback: reparent_children_callback,
        append_before_sibling_callback: append_before_sibling_callback,
        append_based_on_parent_node_callback: append_based_on_parent_node_callback,
        attach_declarative_shadow_callback: attach_declarative_shadow_callback,
        allow_declarative_shadow: allow_declarative_shadow,
        input: None,
        xml: None,
    };

    let bytes = unsafe { std::slice::from_raw_parts(html, len) };
    parse_document_text(sink, &String::from_utf8_lossy(bytes));
}

/// Parse an HTML document with encoding conversion.
/// If charset is provided, converts from that encoding to UTF-8 before parsing.
/// Uses Cow<str> internally so no allocation if content is already valid UTF-8.
#[no_mangle]
pub extern "C" fn html5ever_parse_document_with_encoding(
    html: *mut c_uchar,
    len: usize,
    charset: *const c_uchar,
    charset_len: usize,
    document: Ref,
    ctx: Ref,
    create_element_callback: CreateElementCallback,
    append_callback: AppendCallback,
    parse_error_callback: ParseErrorCallback,
    pop_callback: PopCallback,
    create_comment_callback: CreateCommentCallback,
    create_processing_instruction: CreateProcessingInstruction,
    append_doctype_to_document: AppendDoctypeToDocumentCallback,
    add_attrs_if_missing_callback: AddAttrsIfMissingCallback,
    get_template_contents_callback: GetTemplateContentsCallback,
    remove_from_parent_callback: RemoveFromParentCallback,
    reparent_children_callback: ReparentChildrenCallback,
    append_before_sibling_callback: AppendBeforeSiblingCallback,
    append_based_on_parent_node_callback: AppendBasedOnParentNodeCallback,
    attach_declarative_shadow_callback: AttachDeclarativeShadowCallback,
    allow_declarative_shadow: bool,
) -> () {
    if html.is_null() || len == 0 {
        return ();
    }

    let input = unsafe { std::slice::from_raw_parts(html, len) };
    let charset_bytes = if charset.is_null() {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(charset, charset_len) }
    };

    // Decode to UTF-8. Returns Cow<str> - no allocation if already valid UTF-8.
    let encoding = Encoding::for_label(charset_bytes).unwrap_or(encoding_rs::UTF_8);
    let (decoded, _, _) = encoding.decode(input);

    let arena = typed_arena::Arena::new();

    let sink = sink::Sink {
        ctx: ctx,
        arena: &arena,
        document: document,
        quirks_mode: Cell::new(QuirksMode::NoQuirks),
        pop_callback: pop_callback,
        append_callback: append_callback,
        parse_error_callback: parse_error_callback,
        create_element_callback: create_element_callback,
        create_comment_callback: create_comment_callback,
        create_processing_instruction: create_processing_instruction,
        append_doctype_to_document: append_doctype_to_document,
        add_attrs_if_missing_callback: add_attrs_if_missing_callback,
        get_template_contents_callback: get_template_contents_callback,
        remove_from_parent_callback: remove_from_parent_callback,
        reparent_children_callback: reparent_children_callback,
        append_before_sibling_callback: append_before_sibling_callback,
        append_based_on_parent_node_callback: append_based_on_parent_node_callback,
        attach_declarative_shadow_callback: attach_declarative_shadow_callback,
        allow_declarative_shadow: allow_declarative_shadow,
        input: None,
        xml: None,
    };

    parse_document_text(sink, &decoded);
}

// What the tokenizer is given at a time. Bounds the copy of the input that's
// alive during the parse: tendrils own their buffer, so feeding the document
// as one would duplicate all of it.
const FEED_CHUNK: usize = 64 * 1024;

// parse_document(sink, Default::default()).one(text), fed in chunks and with
// the sink knowing where the tokenizer is in the input. `text` is read
// throughout, so it has to survive the scripts the parse runs.
fn parse_document_text(sink: sink::Sink, text: &str) {
    let queue = BufferQueue::default();
    let unfed = Cell::new(text.len());
    let sink = sink::Sink {
        input: Some(sink::DocumentInput::new(text, &queue, &unfed)),
        ..sink
    };
    let tokenizer = Tokenizer::new(
        TreeBuilder::new(sink, Default::default()),
        Default::default(),
    );

    let mut rest = text;
    while !rest.is_empty() {
        let mut len = rest.len().min(FEED_CHUNK);
        while !rest.is_char_boundary(len) {
            len -= 1;
        }
        let (chunk, tail) = rest.split_at(len);
        rest = tail;
        unfed.set(rest.len());
        queue.push_back(StrTendril::from(chunk));
        while !matches!(tokenizer.feed(&queue), TokenizerResult::Done) {}
    }
    tokenizer.end();
}

/// Where the text of the <script> created with `data` starts in its document,
/// when a document parse created it.
#[no_mangle]
pub extern "C" fn html5ever_script_text_position(data: *const c_void) -> CNullable<TextPosition> {
    let data = unsafe { &*(data as *const sink::ElementData) };
    match data.text_position {
        Some(position) => CNullable::some(position),
        None => CNullable::none(),
    }
}

// === Encoding API for TextDecoder ===

/// Result of encoding label lookup
#[repr(C)]
pub struct EncodingInfo {
    /// 0 = not found, 1 = found
    pub found: u8,
    /// Opaque handle to the encoding (actually &'static Encoding)
    pub handle: *const c_void,
    /// Length of canonical name
    pub name_len: usize,
    /// Pointer to canonical encoding name (static, lowercase)
    pub name_ptr: *const c_uchar,
}

/// Look up an encoding by its label (case-insensitive, whitespace-trimmed)
#[no_mangle]
pub extern "C" fn encoding_for_label(label: *const c_uchar, label_len: usize) -> EncodingInfo {
    if label.is_null() || label_len == 0 {
        return EncodingInfo {
            found: 0,
            name_len: 0,
            handle: std::ptr::null(),
            name_ptr: std::ptr::null(),
        };
    }

    let label_bytes = unsafe { std::slice::from_raw_parts(label, label_len) };

    match Encoding::for_label(label_bytes) {
        Some(encoding) => {
            let name = encoding.name();
            EncodingInfo {
                found: 1,
                name_len: name.len(),
                name_ptr: name.as_ptr(),
                handle: encoding as *const _ as *const c_void,
            }
        }
        None => EncodingInfo {
            found: 0,
            name_len: 0,
            name_ptr: std::ptr::null(),
            handle: std::ptr::null(),
        },
    }
}

/// Calculate maximum UTF-8 buffer size needed for decoding
#[no_mangle]
pub extern "C" fn encoding_max_utf8_buffer_length(
    handle: *const c_void,
    input_len: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let encoding: &'static Encoding = unsafe { &*(handle as *const Encoding) };
    let decoder = encoding.new_decoder();
    decoder.max_utf8_buffer_length(input_len).unwrap_or(0)
}

/// Result of decoding operation
#[repr(C)]
pub struct DecodeResult {
    /// 0 = no errors, 1 = had malformed sequences (replaced with U+FFFD)
    pub had_errors: u8,
    /// Number of input bytes consumed
    pub bytes_read: usize,
    /// Number of UTF-8 bytes written to output buffer
    pub bytes_written: usize,
}

/// Decode bytes from source encoding to UTF-8
/// For streaming, set is_last=0; for final/complete decode, set is_last=1
#[no_mangle]
pub extern "C" fn encoding_decode(
    handle: *const c_void,
    input: *const c_uchar,
    input_len: usize,
    output: *mut c_uchar,
    output_len: usize,
    is_last: u8,
) -> DecodeResult {
    if handle.is_null() || output.is_null() {
        return DecodeResult {
            had_errors: 1,
            bytes_read: 0,
            bytes_written: 0,
        };
    }

    let encoding: &'static Encoding = unsafe { &*(handle as *const Encoding) };
    let input_bytes = if input.is_null() || input_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(input, input_len) }
    };
    let output_slice = unsafe { std::slice::from_raw_parts_mut(output, output_len) };

    let mut decoder = encoding.new_decoder();
    let last = is_last != 0;

    let (result, bytes_read, bytes_written, had_errors) =
        decoder.decode_to_utf8(input_bytes, output_slice, last);

    // If output buffer was too small, we still report what we could process
    let _ = result; // CoderResult::InputEmpty or CoderResult::OutputFull

    DecodeResult {
        had_errors: if had_errors { 1 } else { 0 },
        bytes_read,
        bytes_written,
    }
}

// === Streaming Decoder API ===

use encoding_rs::Decoder;

/// Create a streaming decoder that maintains state across calls.
/// It does no BOM sniffing: a BOM decodes to U+FEFF, as TextDecoder needs.
#[no_mangle]
pub extern "C" fn encoding_decoder_new(handle: *const c_void) -> *mut c_void {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let encoding: &'static Encoding = unsafe { &*(handle as *const Encoding) };
    let decoder = Box::new(encoding.new_decoder_without_bom_handling());
    Box::into_raw(decoder) as *mut c_void
}

/// The size and alignment of a streaming decoder, for `encoding_decoder_init`.
#[no_mangle]
pub extern "C" fn encoding_decoder_size() -> usize {
    std::mem::size_of::<Decoder>()
}

#[no_mangle]
pub extern "C" fn encoding_decoder_align() -> usize {
    std::mem::align_of::<Decoder>()
}

/// Like `encoding_decoder_new`, but in `out`, which the caller owns: at least
/// `encoding_decoder_size()` bytes aligned to `encoding_decoder_align()`. A
/// Decoder holds no heap memory, so it's never freed.
#[no_mangle]
pub extern "C" fn encoding_decoder_init(handle: *const c_void, out: *mut c_void) -> u8 {
    if handle.is_null() || out.is_null() {
        return 0;
    }
    let encoding: &'static Encoding = unsafe { &*(handle as *const Encoding) };
    unsafe { std::ptr::write(out as *mut Decoder, encoding.new_decoder_without_bom_handling()) };
    1
}

/// The most UTF-8 a streaming decoder can write for `input_len` more bytes,
/// counting what it holds from earlier input.
#[no_mangle]
pub extern "C" fn encoding_decoder_max_utf8_buffer_length(
    decoder_ptr: *const c_void,
    input_len: usize,
) -> usize {
    if decoder_ptr.is_null() {
        return 0;
    }
    let decoder: &Decoder = unsafe { &*(decoder_ptr as *const Decoder) };
    decoder.max_utf8_buffer_length(input_len).unwrap_or(0)
}

/// Decode using a streaming decoder (maintains state for incomplete sequences)
#[no_mangle]
pub extern "C" fn encoding_decoder_decode(
    decoder_ptr: *mut c_void,
    input: *const c_uchar,
    input_len: usize,
    output: *mut c_uchar,
    output_len: usize,
    is_last: u8,
) -> DecodeResult {
    if decoder_ptr.is_null() || output.is_null() {
        return DecodeResult {
            had_errors: 1,
            bytes_read: 0,
            bytes_written: 0,
        };
    }

    let decoder: &mut Decoder = unsafe { &mut *(decoder_ptr as *mut Decoder) };
    let input_bytes = if input.is_null() || input_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(input, input_len) }
    };
    let output_slice = unsafe { std::slice::from_raw_parts_mut(output, output_len) };

    let last = is_last != 0;
    let (result, bytes_read, bytes_written, had_errors) =
        decoder.decode_to_utf8(input_bytes, output_slice, last);

    let _ = result;

    DecodeResult {
        had_errors: if had_errors { 1 } else { 0 },
        bytes_read,
        bytes_written,
    }
}

/// Free a streaming decoder
#[no_mangle]
pub extern "C" fn encoding_decoder_free(decoder_ptr: *mut c_void) {
    if !decoder_ptr.is_null() {
        unsafe {
            drop(Box::from_raw(decoder_ptr as *mut Decoder));
        }
    }
}

// === Encoding API (UTF-8 to legacy encoding with NCR fallback) ===

/// Result of encoding operation
#[repr(C)]
pub struct EncodeResult {
    /// 0 = success, 1 = output buffer too small
    pub status: u8,
    /// Number of input bytes consumed
    pub bytes_read: usize,
    /// Number of bytes written to output buffer
    pub bytes_written: usize,
}

/// Encode UTF-8 to a legacy encoding, replacing unencodable characters with
/// HTML decimal numeric character references (&#codepoint;).
///
/// This is used for URL query string encoding per WHATWG URL spec.
/// encoding_rs's encode_from_utf8 already produces NCRs for unmappable chars.
#[no_mangle]
pub extern "C" fn encoding_encode_with_ncr(
    handle: *const c_void,
    input: *const c_uchar,
    input_len: usize,
    output: *mut c_uchar,
    output_capacity: usize,
) -> EncodeResult {
    if handle.is_null() || output.is_null() {
        return EncodeResult {
            status: 1,
            bytes_read: 0,
            bytes_written: 0,
        };
    }

    let encoding: &'static Encoding = unsafe { &*(handle as *const Encoding) };

    let input_str = if input.is_null() || input_len == 0 {
        ""
    } else {
        let bytes = unsafe { std::slice::from_raw_parts(input, input_len) };
        match std::str::from_utf8(bytes) {
            Ok(s) => s,
            Err(_) => {
                return EncodeResult {
                    status: 1,
                    bytes_read: 0,
                    bytes_written: 0,
                };
            }
        }
    };

    // For UTF-8 encoding, just copy directly (no NCR needed)
    if encoding == encoding_rs::UTF_8 {
        if input_len > output_capacity {
            return EncodeResult {
                bytes_read: 0,
                bytes_written: 0,
                status: 1,
            };
        }
        let output_slice = unsafe { std::slice::from_raw_parts_mut(output, output_capacity) };
        output_slice[..input_len].copy_from_slice(input_str.as_bytes());
        return EncodeResult {
            bytes_read: input_len,
            bytes_written: input_len,
            status: 0,
        };
    }

    let output_slice = unsafe { std::slice::from_raw_parts_mut(output, output_capacity) };
    let mut encoder = encoding.new_encoder();

    // encode_from_utf8 automatically produces NCRs for unmappable characters
    let (result, bytes_read, bytes_written, _had_unmappables) =
        encoder.encode_from_utf8(input_str, output_slice, true);

    match result {
        encoding_rs::CoderResult::InputEmpty => EncodeResult {
            bytes_read,
            bytes_written,
            status: 0,
        },
        encoding_rs::CoderResult::OutputFull => EncodeResult {
            bytes_read,
            bytes_written,
            status: 1,
        },
    }
}

/// Calculate maximum output buffer size needed for encoding with NCR fallback.
/// Worst case: every character becomes &#codepoint; where codepoint is up to 7 digits.
#[no_mangle]
pub extern "C" fn encoding_max_encode_buffer_length(
    handle: *const c_void,
    input_len: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let encoding: &'static Encoding = unsafe { &*(handle as *const Encoding) };
    let encoder = encoding.new_encoder();
    // This returns the max buffer size accounting for NCR expansion
    encoder
        .max_buffer_length_from_utf8_if_no_unmappables(input_len)
        .map(|len| {
            // Add extra space for potential NCRs (each char could become &#nnnnnn; = 10 bytes)
            // But realistically, most chars are mappable, so add 2x as safety margin
            len.saturating_mul(2)
        })
        .unwrap_or(input_len * 10)
}

/// Looks `name` (an HTML named character reference without its leading '&')
/// up in html5ever's table. Returns 0 when no reference starts with `name`, 1
/// when `name` is only a prefix of one, and 2 for a full reference, whose
/// codepoints are written to `out` (the second is 0 for single-codepoint ones).
#[no_mangle]
pub extern "C" fn html5ever_named_character_reference(
    name: *const c_uchar,
    len: usize,
    out: *mut [u32; 2],
) -> u8 {
    let bytes = unsafe { std::slice::from_raw_parts(name, len) };
    let Ok(name) = std::str::from_utf8(bytes) else {
        return 0;
    };
    match html5ever::data::NAMED_ENTITIES.get(name) {
        None => 0,
        Some(&(0, _)) => 1,
        Some(&(c1, c2)) => {
            unsafe { *out = [c1, c2] };
            2
        }
    }
}

#[no_mangle]
pub extern "C" fn html5ever_parse_fragment(
    html: *mut c_uchar,
    len: usize,
    context_name: *const c_uchar,
    context_name_len: usize,
    context_ns: u8,
    document: Ref,
    ctx: Ref,
    create_element_callback: CreateElementCallback,
    create_context_element_callback: CreateElementCallback,
    append_callback: AppendCallback,
    parse_error_callback: ParseErrorCallback,
    pop_callback: PopCallback,
    create_comment_callback: CreateCommentCallback,
    create_processing_instruction: CreateProcessingInstruction,
    append_doctype_to_document: AppendDoctypeToDocumentCallback,
    add_attrs_if_missing_callback: AddAttrsIfMissingCallback,
    get_template_contents_callback: GetTemplateContentsCallback,
    remove_from_parent_callback: RemoveFromParentCallback,
    reparent_children_callback: ReparentChildrenCallback,
    append_before_sibling_callback: AppendBeforeSiblingCallback,
    append_based_on_parent_node_callback: AppendBasedOnParentNodeCallback,
    attach_declarative_shadow_callback: AttachDeclarativeShadowCallback,
    allow_declarative_shadow: bool,
) -> () {
    let arena = typed_arena::Arena::new();

    let sink = sink::Sink {
        ctx: ctx,
        arena: &arena,
        document: document,
        quirks_mode: Cell::new(QuirksMode::NoQuirks),
        pop_callback: pop_callback,
        append_callback: append_callback,
        parse_error_callback: parse_error_callback,
        create_element_callback: create_element_callback,
        create_comment_callback: create_comment_callback,
        create_processing_instruction: create_processing_instruction,
        append_doctype_to_document: append_doctype_to_document,
        add_attrs_if_missing_callback: add_attrs_if_missing_callback,
        get_template_contents_callback: get_template_contents_callback,
        remove_from_parent_callback: remove_from_parent_callback,
        reparent_children_callback: reparent_children_callback,
        append_before_sibling_callback: append_before_sibling_callback,
        append_based_on_parent_node_callback: append_based_on_parent_node_callback,
        attach_declarative_shadow_callback: attach_declarative_shadow_callback,
        allow_declarative_shadow: allow_declarative_shadow,
        input: None,
        xml: None,
    };

    // Empty input still goes through the parser: in an <html> context it
    // creates <head> and <body>.
    let bytes: &[u8] = if html.is_null() || len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(html, len) }
    };

    // The initial state of the parser is dertmined by the context element.
    // E.g., parsing the content of a script tag behaves differently than
    // parsing the content of the body.
    let context_local = if context_name.is_null() || context_name_len == 0 {
        LocalName::from("body")
    } else {
        let name_bytes = unsafe { std::slice::from_raw_parts(context_name, context_name_len) };
        match std::str::from_utf8(name_bytes) {
            Ok(name) => LocalName::from(name),
            Err(_) => LocalName::from("body"),
        }
    };

    // Only a document's input stream may have a single leading U+FEFF BOM
    // stripped; fragment parsing (innerHTML, setHTMLUnsafe, etc.) must preserve
    // a leading U+FEFF as a ZWNBSP.
    let opts = ParseOpts {
        tokenizer: html5ever::tokenizer::TokenizerOpts {
            discard_bom: false,
            ..Default::default()
        },
        ..Default::default()
    };

    // An svg or math context makes the fragment foreign content, so e.g.
    // <symbol> lands in the SVG namespace (0: html, 1: svg, 2: mathml).
    let context_namespace = match context_ns {
        1 => ns!(svg),
        2 => ns!(mathml),
        _ => ns!(html),
    };
    let context_qname = QualName::new(None, context_namespace, context_local);
    let context_data = arena.alloc(sink::ElementData {
        qname: context_qname.clone(),
        mathml_annotation_xml_integration_point: false,
        text_position: None,
    });
    let mut context_attrs = CAttributeIterator {
        vec: vec![],
        pos: 0,
    };
    let context_elem = unsafe {
        (create_context_element_callback)(
            ctx,
            context_data as *mut _ as *mut c_void,
            CQualName::create(&context_qname),
            &mut context_attrs as *mut _ as *mut c_void,
        )
    };

    parse_fragment_for_element(
        sink,
        opts,
        context_elem,
        false, // context_element_allows_scripting
        None,  // form_element
    )
    .from_utf8()
    .one(bytes);
}

#[no_mangle]
pub extern "C" fn html5ever_attribute_iterator_next(
    c_iter: *const c_void,
) -> CNullable<CAttribute> {
    let iter: &mut CAttributeIterator = unsafe { &mut *(c_iter as *mut CAttributeIterator) };

    let pos = iter.pos;
    if pos == iter.vec.len() {
        return CNullable::<CAttribute>::none();
    }

    let attr = &iter.vec[pos];
    iter.pos += 1;
    CNullable::<CAttribute>::some(CAttribute {
        name: CQualName::create(&attr.name),
        value: StringSlice {
            ptr: attr.value.as_ptr(),
            len: attr.value.len(),
        },
    })
}

#[no_mangle]
pub extern "C" fn html5ever_attribute_iterator_count(c_iter: *const c_void) -> usize {
    let iter: &mut CAttributeIterator = unsafe { &mut *(c_iter as *mut CAttributeIterator) };
    return iter.vec.len();
}

// Streaming parser API
// The Parser type from html5ever implements TendrilSink and supports streaming
pub struct StreamingParser {
    #[allow(dead_code)]
    arena: Box<typed_arena::Arena<sink::ElementData>>,
    parser: Box<dyn std::any::Any>,
}

#[no_mangle]
pub extern "C" fn html5ever_streaming_parser_create(
    document: Ref,
    ctx: Ref,
    create_element_callback: CreateElementCallback,
    append_callback: AppendCallback,
    parse_error_callback: ParseErrorCallback,
    pop_callback: PopCallback,
    create_comment_callback: CreateCommentCallback,
    create_processing_instruction: CreateProcessingInstruction,
    append_doctype_to_document: AppendDoctypeToDocumentCallback,
    add_attrs_if_missing_callback: AddAttrsIfMissingCallback,
    get_template_contents_callback: GetTemplateContentsCallback,
    remove_from_parent_callback: RemoveFromParentCallback,
    reparent_children_callback: ReparentChildrenCallback,
    append_before_sibling_callback: AppendBeforeSiblingCallback,
    append_based_on_parent_node_callback: AppendBasedOnParentNodeCallback,
    attach_declarative_shadow_callback: AttachDeclarativeShadowCallback,
    allow_declarative_shadow: bool,
) -> *mut c_void {
    let arena = Box::new(typed_arena::Arena::new());

    // SAFETY: We're creating a self-referential structure here.
    // The arena is stored in the StreamingParser and lives as long as the parser.
    // The sink contains a reference to the arena that's valid for the parser's lifetime.
    let arena_ref: &'static typed_arena::Arena<sink::ElementData> =
        unsafe { std::mem::transmute(arena.as_ref()) };

    let sink = sink::Sink {
        ctx: ctx,
        arena: arena_ref,
        document: document,
        quirks_mode: Cell::new(QuirksMode::NoQuirks),
        pop_callback: pop_callback,
        append_callback: append_callback,
        parse_error_callback: parse_error_callback,
        create_element_callback: create_element_callback,
        create_comment_callback: create_comment_callback,
        create_processing_instruction: create_processing_instruction,
        append_doctype_to_document: append_doctype_to_document,
        add_attrs_if_missing_callback: add_attrs_if_missing_callback,
        get_template_contents_callback: get_template_contents_callback,
        remove_from_parent_callback: remove_from_parent_callback,
        reparent_children_callback: reparent_children_callback,
        append_before_sibling_callback: append_before_sibling_callback,
        append_based_on_parent_node_callback: append_based_on_parent_node_callback,
        attach_declarative_shadow_callback: attach_declarative_shadow_callback,
        allow_declarative_shadow: allow_declarative_shadow,
        input: None,
        xml: None,
    };

    // Create a parser which implements TendrilSink for streaming parsing
    let parser = parse_document(sink, ParseOpts::default());

    let streaming_parser = Box::new(StreamingParser {
        arena,
        parser: Box::new(parser),
    });

    return Box::into_raw(streaming_parser) as *mut c_void;
}

#[no_mangle]
pub extern "C" fn html5ever_streaming_parser_feed(
    parser_ptr: *mut c_void,
    html: *const c_uchar,
    len: usize,
) -> i32 {
    if parser_ptr.is_null() || html.is_null() || len == 0 {
        return 0;
    }

    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let streaming_parser = unsafe { &mut *(parser_ptr as *mut StreamingParser) };
        let bytes = unsafe { std::slice::from_raw_parts(html, len) };

        // Convert bytes to UTF-8 string
        if let Ok(s) = std::str::from_utf8(bytes) {
            let tendril = StrTendril::from(s);

            // Feed the chunk to the parser
            // The Parser implements TendrilSink, so we can call process() on it
            let parser = streaming_parser
                .parser
                .downcast_mut::<Parser<sink::Sink>>()
                .expect("Invalid parser type");

            parser.process(tendril);
        }
    }));

    match result {
        Ok(_) => 0,   // Success
        Err(_) => -1, // Panic occurred
    }
}

#[no_mangle]
pub extern "C" fn html5ever_streaming_parser_finish(parser_ptr: *mut c_void) {
    if parser_ptr.is_null() {
        return;
    }

    let streaming_parser = unsafe { Box::from_raw(parser_ptr as *mut StreamingParser) };

    // Extract and finish the parser
    let parser = streaming_parser
        .parser
        .downcast::<Parser<sink::Sink>>()
        .expect("Invalid parser type");

    // Finish consumes the parser, which will call finish() on the sink
    parser.finish();

    // Note: The arena will be dropped here automatically
}

#[no_mangle]
pub extern "C" fn html5ever_streaming_parser_destroy(parser_ptr: *mut c_void) {
    if parser_ptr.is_null() {
        return;
    }

    // Drop the parser box without finishing
    // This is for cases where you want to cancel parsing
    unsafe {
        drop(Box::from_raw(parser_ptr as *mut StreamingParser));
    }
}

#[no_mangle]
pub extern "C" fn xml5ever_parse_document(
    xml: *mut c_uchar,
    len: usize,
    document: Ref,
    ctx: Ref,
    create_element_callback: CreateElementCallback,
    append_callback: AppendCallback,
    parse_error_callback: ParseErrorCallback,
    pop_callback: PopCallback,
    create_comment_callback: CreateCommentCallback,
    create_cdata_callback: CreateCDATASectionCallback,
    create_processing_instruction: CreateProcessingInstruction,
    append_doctype_to_document: AppendDoctypeToDocumentCallback,
    add_attrs_if_missing_callback: AddAttrsIfMissingCallback,
    get_template_contents_callback: GetTemplateContentsCallback,
    remove_from_parent_callback: RemoveFromParentCallback,
    reparent_children_callback: ReparentChildrenCallback,
    append_before_sibling_callback: AppendBeforeSiblingCallback,
    append_based_on_parent_node_callback: AppendBasedOnParentNodeCallback,
    attach_declarative_shadow_callback: AttachDeclarativeShadowCallback,
    allow_declarative_shadow: bool,
) -> () {
    if xml.is_null() || len == 0 {
        return ();
    }

    let arena = typed_arena::Arena::new();
    let xml_state = xml::XmlState::new(Some(create_cdata_callback));

    let sink = sink::Sink {
        ctx: ctx,
        arena: &arena,
        document: document,
        quirks_mode: Cell::new(QuirksMode::NoQuirks),
        pop_callback: pop_callback,
        append_callback: append_callback,
        parse_error_callback: parse_error_callback,
        create_element_callback: create_element_callback,
        create_comment_callback: create_comment_callback,
        create_processing_instruction: create_processing_instruction,
        append_doctype_to_document: append_doctype_to_document,
        add_attrs_if_missing_callback: add_attrs_if_missing_callback,
        get_template_contents_callback: get_template_contents_callback,
        remove_from_parent_callback: remove_from_parent_callback,
        reparent_children_callback: reparent_children_callback,
        append_before_sibling_callback: append_before_sibling_callback,
        append_based_on_parent_node_callback: append_based_on_parent_node_callback,
        attach_declarative_shadow_callback: attach_declarative_shadow_callback,
        allow_declarative_shadow: allow_declarative_shadow,
        input: None,
        xml: Some(&xml_state),
    };

    let bytes = unsafe { std::slice::from_raw_parts(xml, len) };
    let bytes = strip_doctype_internal_subset(bytes);
    let tb = xml5ever::tree_builder::XmlTreeBuilder::new(sink, Default::default());
    let tokenizer = xml5ever::tokenizer::XmlTokenizer::new(
        XmlTokenSink {
            tb,
            depth: Cell::new(0),
            xml: &xml_state,
            cdata: RefCell::new(None),
        },
        xml5ever::tokenizer::XmlTokenizerOpts {
            discard_bom: false,
            ..Default::default()
        },
    );
    html5ever::tendril::stream::Utf8LossyDecoder::new(XmlDocumentParser {
        tokenizer,
        input_buffer: Default::default(),
        text: StrTendril::new(),
    })
    .one(&*bytes);
}

// Runs xml5ever over `xml` without building a tree, reporting every error
// through `parse_error_callback`, so the caller can decide between the XML
// and HTML parsers before any node is created (or script run).
#[no_mangle]
pub extern "C" fn xml5ever_validate_document(
    xml: *mut c_uchar,
    len: usize,
    ctx: Ref,
    parse_error_callback: ParseErrorCallback,
) -> () {
    if xml.is_null() || len == 0 {
        return ();
    }

    let xml_state = xml::XmlState::new(None);
    let sink = ValidateSink {
        ctx: ctx,
        parse_error_callback: parse_error_callback,
        names: std::cell::RefCell::new(Vec::new()),
    };

    let bytes = unsafe { std::slice::from_raw_parts(xml, len) };
    let bytes = strip_doctype_internal_subset(bytes);
    let tb = xml5ever::tree_builder::XmlTreeBuilder::new(sink, Default::default());
    let tokenizer = xml5ever::tokenizer::XmlTokenizer::new(
        XmlTokenSink {
            tb,
            depth: Cell::new(0),
            xml: &xml_state,
            cdata: RefCell::new(None),
        },
        xml5ever::tokenizer::XmlTokenizerOpts {
            discard_bom: false,
            ..Default::default()
        },
    );
    html5ever::tendril::stream::Utf8LossyDecoder::new(XmlDocumentParser {
        tokenizer,
        input_buffer: Default::default(),
        text: StrTendril::new(),
    })
    .one(&*bytes);
}

pub type RootAttributeCallback =
    unsafe extern "C" fn(ctx: Ref, name: StringSlice, value: StringSlice);

// Tokenizes `xml` up to its root element's start tag, without building a
// tree, and reports the tag's unprefixed attributes through `callback`.
// False when the root element isn't an unprefixed `local`, or when its start
// tag isn't complete in `xml` (the caller may pass a cut-off prefix).
#[no_mangle]
pub extern "C" fn xml5ever_root_element(
    xml: *const c_uchar,
    len: usize,
    local: *const c_uchar,
    local_len: usize,
    ctx: Ref,
    callback: RootAttributeCallback,
) -> bool {
    if xml.is_null() || len == 0 {
        return false;
    }
    let bytes = unsafe { std::slice::from_raw_parts(xml, len) };
    let local = unsafe { std::slice::from_raw_parts(local, local_len) };
    let bytes = strip_doctype_internal_subset(bytes);
    let text = String::from_utf8_lossy(&bytes);

    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let tokenizer =
            xml5ever::tokenizer::XmlTokenizer::new(RootTagSink::default(), Default::default());
        let queue = BufferQueue::default();
        queue.push_back(StrTendril::from(&*text));
        // No end(): at EOF the tokenizer would close a cut-off tag.
        let _ = tokenizer.feed(&queue);
        let Some(tag) = tokenizer.sink.root.take() else {
            return false;
        };
        if tag.name.prefix.is_some() || tag.name.local.as_bytes() != local {
            return false;
        }
        for attr in tag.attrs.iter().filter(|a| a.name.prefix.is_none()) {
            let name = StringSlice {
                ptr: attr.name.local.as_ptr(),
                len: attr.name.local.len(),
            };
            let value = StringSlice {
                ptr: attr.value.as_ptr(),
                len: attr.value.len(),
            };
            unsafe { callback(ctx, name, value) };
        }
        true
    }))
    .unwrap_or(false)
}

// Keeps the first tag, if it starts the root element, and stops there.
#[derive(Default)]
struct RootTagSink {
    root: RefCell<Option<xml5ever::tokenizer::Tag>>,
    // Text before the root element: not a well-formed document. (The
    // tokenizer ignores what the sink returns for text, so it can't stop.)
    text_seen: Cell<bool>,
}

impl xml5ever::tokenizer::TokenSink for RootTagSink {
    type Handle = ();

    fn process_token(
        &self,
        token: xml5ever::tokenizer::Token,
    ) -> xml5ever::tokenizer::ProcessResult<()> {
        use xml5ever::tokenizer::{ProcessResult, TagKind, Token};
        match token {
            Token::Tag(tag) => {
                if !self.text_seen.get()
                    && matches!(tag.kind, TagKind::StartTag | TagKind::EmptyTag)
                {
                    *self.root.borrow_mut() = Some(tag);
                }
                // Script is the tokenizer's only way to stop before the input ends.
                ProcessResult::Script(())
            }
            Token::Characters(text) => {
                if !text.chars().all(|c| matches!(c, ' ' | '\t' | '\r' | '\n')) {
                    self.text_seen.set(true);
                }
                ProcessResult::Continue
            }
            _ => ProcessResult::Continue,
        }
    }
}

// A TreeSink that only keeps what the tree builder queries back: element
// names, so end tags can be matched. A handle is an index into `names`; the
// document and non-element nodes share index 0.
struct ValidateSink {
    ctx: Ref,
    parse_error_callback: ParseErrorCallback,
    names: std::cell::RefCell<Vec<QualName>>,
}

impl xml5ever::tree_builder::TreeSink for ValidateSink {
    type Handle = usize;
    type Output = ();
    type ElemName<'a> = std::cell::Ref<'a, QualName>;

    fn finish(self) -> () {}

    fn parse_error(&self, err: std::borrow::Cow<'static, str>) {
        unsafe {
            (self.parse_error_callback)(
                self.ctx,
                StringSlice {
                    ptr: err.as_ptr(),
                    len: err.len(),
                },
            );
        }
    }

    fn get_document(&self) -> usize {
        0
    }

    fn elem_name<'a>(&'a self, target: &'a usize) -> Self::ElemName<'a> {
        std::cell::Ref::map(self.names.borrow(), |names| &names[*target - 1])
    }

    fn create_element(
        &self,
        name: QualName,
        _attrs: Vec<html5ever::Attribute>,
        _flags: html5ever::interface::ElementFlags,
    ) -> usize {
        let mut names = self.names.borrow_mut();
        names.push(name);
        names.len()
    }

    fn create_comment(&self, _text: StrTendril) -> usize {
        0
    }

    fn create_pi(&self, _target: StrTendril, _data: StrTendril) -> usize {
        0
    }

    fn append(&self, _parent: &usize, _child: html5ever::interface::NodeOrText<usize>) {}

    fn append_based_on_parent_node(
        &self,
        _element: &usize,
        _prev_element: &usize,
        _child: html5ever::interface::NodeOrText<usize>,
    ) {
    }

    fn append_doctype_to_document(
        &self,
        _name: StrTendril,
        _public_id: StrTendril,
        _system_id: StrTendril,
    ) {
    }

    fn get_template_contents(&self, target: &usize) -> usize {
        *target
    }

    fn same_node(&self, x: &usize, y: &usize) -> bool {
        x == y
    }

    fn set_quirks_mode(&self, _mode: QuirksMode) {}

    fn append_before_sibling(
        &self,
        _sibling: &usize,
        _new_node: html5ever::interface::NodeOrText<usize>,
    ) {
    }

    fn add_attrs_if_missing(&self, _target: &usize, _attrs: Vec<html5ever::Attribute>) {}

    fn remove_from_parent(&self, _target: &usize) {}

    fn reparent_children(&self, _node: &usize, _new_parent: &usize) {}
}

// xml5ever's tokenizer has no notion of a DOCTYPE internal subset
// (`<!DOCTYPE svg [ <!ENTITY ns_svg "..."> ]>`, as old Illustrator exports
// emit): the `[` ends the doctype as bogus and the declarations tokenize as
// junk before the root, each step a parse error. Nothing in the subset is used
// anyway (no DTD support), so cut it out before tokenizing. Quotes are
// respected; nested `[`/`]` are not (they don't occur in the subset syntax).
fn strip_doctype_internal_subset(bytes: &[u8]) -> std::borrow::Cow<'_, [u8]> {
    let Some(doctype) = bytes.windows(9).position(|w| w == b"<!DOCTYPE") else {
        return std::borrow::Cow::Borrowed(bytes);
    };
    let mut i = doctype + 9;
    let mut quote: Option<u8> = None;
    let mut open = None;
    while i < bytes.len() {
        let c = bytes[i];
        match quote {
            Some(q) => {
                if c == q {
                    quote = None
                }
            }
            None => match c {
                b'"' | b'\'' => quote = Some(c),
                b'>' if open.is_none() => return std::borrow::Cow::Borrowed(bytes),
                b'[' if open.is_none() => open = Some(i),
                b']' if open.is_some() => {
                    let mut out = Vec::with_capacity(bytes.len());
                    out.extend_from_slice(&bytes[..open.unwrap()]);
                    out.extend_from_slice(&bytes[i + 1..]);
                    return std::borrow::Cow::Owned(out);
                }
                _ => {}
            },
        }
        i += 1;
    }
    std::borrow::Cow::Borrowed(bytes)
}

// xml5ever's tree builder silently closes elements still open at EOF, and
// its tokenizer reports nothing either, so a truncated document
// (`<root><a>text`) parses "cleanly". Browsers reject it. This sits between
// the tokenizer and the tree builder, tracks tag nesting from the raw token
// stream, and reports an error when EOF arrives with tags still open.
// It also preserves namespace declarations before binding discards them,
// and collects character tokens while feeding a CDATA section.
struct XmlTokenSink<'xml, H: Clone, S: xml5ever::tree_builder::TreeSink<Handle = H>> {
    tb: xml5ever::tree_builder::XmlTreeBuilder<H, S>,
    depth: Cell<u32>,
    xml: &'xml xml::XmlState,
    cdata: RefCell<Option<StrTendril>>,
}

impl<H: Clone, S: xml5ever::tree_builder::TreeSink<Handle = H>> xml5ever::tokenizer::TokenSink
    for XmlTokenSink<'_, H, S>
{
    type Handle = H;

    fn process_token(
        &self,
        token: xml5ever::tokenizer::Token,
    ) -> xml5ever::tokenizer::ProcessResult<H> {
        use xml5ever::tokenizer::{TagKind, Token};
        if let Token::Characters(text) = &token {
            if let Some(cdata) = self.cdata.borrow_mut().as_mut() {
                cdata.push_tendril(text);
                return xml5ever::tokenizer::ProcessResult::Continue;
            }
        }
        match &token {
            Token::Tag(tag) => {
                if matches!(tag.kind, TagKind::StartTag | TagKind::EmptyTag) {
                    self.xml.preserve_namespaces(&tag.attrs);
                }
                match tag.kind {
                    TagKind::StartTag => self.depth.set(self.depth.get() + 1),
                    TagKind::EndTag | TagKind::ShortTag => {
                        self.depth.set(self.depth.get().saturating_sub(1))
                    }
                    TagKind::EmptyTag => {}
                }
            }
            Token::EndOfFile => {
                if self.depth.get() > 0 {
                    self.tb
                        .sink
                        .parse_error(std::borrow::Cow::Borrowed("Unclosed element at EOF"));
                }
            }
            // The XML declaration isn't a processing instruction, so no node
            // is created for it. xml5ever doesn't validate it.
            Token::ProcessingInstruction(pi) if &*pi.target == "xml" => {
                if !is_valid_xml_declaration(&pi.data) {
                    self.tb
                        .sink
                        .parse_error(std::borrow::Cow::Borrowed("Invalid XML declaration"));
                }
                return xml5ever::tokenizer::ProcessResult::Continue;
            }
            _ => {}
        }
        self.tb.process_token(token)
    }

    fn end(&self) {
        self.tb.end()
    }
}

// The declaration must start with `version="1.x"`: browsers accept any 1.x
// (XML 1.0 5th edition's VersionNum is `1.[0-9]+`) and reject everything else.
fn is_valid_xml_declaration(data: &str) -> bool {
    fn trim(s: &str) -> &str {
        s.trim_start_matches([' ', '\t', '\r', '\n'])
    }
    let Some(rest) = trim(data).strip_prefix("version").map(trim) else {
        return false;
    };
    let Some(rest) = rest.strip_prefix('=').map(trim) else {
        return false;
    };
    let Some(quote) = rest.chars().next().filter(|c| *c == '"' || *c == '\'') else {
        return false;
    };
    let Some((version, _)) = rest[1..].split_once(quote) else {
        return false;
    };
    match version.strip_prefix("1.") {
        Some(minor) => !minor.is_empty() && minor.bytes().all(|b| b.is_ascii_digit()),
        None => false,
    }
}

// xml5ever::driver::XmlParser, minus the tree-builder-typed tokenizer so the
// XmlTokenSink can sit in between.
struct XmlDocumentParser<'xml, H: Clone, S: xml5ever::tree_builder::TreeSink<Handle = H>> {
    tokenizer: xml5ever::tokenizer::XmlTokenizer<XmlTokenSink<'xml, H, S>>,
    input_buffer: xml5ever::buffer_queue::BufferQueue,
    text: StrTendril,
}

impl<H: Clone, S: xml5ever::tree_builder::TreeSink<Handle = H>> XmlDocumentParser<'_, H, S> {
    fn feed(&self, start: usize, end: usize) {
        if start == end {
            return;
        }
        self.input_buffer
            .push_back(self.text.subtendril(start as u32, (end - start) as u32));
        while let xml5ever::TokenizerResult::Script(_) = self.tokenizer.feed(&self.input_buffer) {}
    }
}

impl<H: Clone, S: xml5ever::tree_builder::TreeSink<Handle = H>>
    TendrilSink<html5ever::tendril::fmt::UTF8> for XmlDocumentParser<'_, H, S>
{
    type Output = ();

    fn process(&mut self, t: StrTendril) {
        // Decode the complete document before locating CDATA boundaries: a
        // UTF-8 decoder chunk can end in the middle of a markup delimiter.
        self.text.push_tendril(&t);
    }

    fn error(&mut self, desc: std::borrow::Cow<'static, str>) {
        self.tokenizer.sink.tb.sink.parse_error(desc)
    }

    fn finish(self) -> () {
        use xml5ever::tokenizer::{Token, TokenSink};

        // xml5ever discards a BOM at the start of every feed, so handle it
        // once here and preserve U+FEFF after a CDATA section.
        let mut offset = if self.text.starts_with('\u{FEFF}') {
            3
        } else {
            0
        };
        while let Some((content_start, end)) = xml::next_cdata(&self.text, offset) {
            // The tokenizer can keep a preceding character reference pending
            // until it sees '<'. Flush it before collecting the section.
            self.feed(offset, content_start);
            let sink = &self.tokenizer.sink;
            sink.cdata.replace(Some(StrTendril::new()));
            self.feed(content_start, end);
            let data = sink.cdata.take().unwrap();
            if sink.depth.get() == 0 {
                sink.tb.sink.parse_error(std::borrow::Cow::Borrowed(
                    "CDATA outside the document element",
                ));
            } else {
                // TreeSink has no CDATA hook. Reuse the tree builder's comment
                // insertion to reach the current parent, but create a CDATA
                // node in our sink. This also preserves empty sections.
                sink.xml.creating_cdata.set(true);
                sink.tb.process_token(Token::Comment(data));
                sink.xml.creating_cdata.set(false);
            }
            offset = end;
        }
        self.feed(offset, self.text.len());
        self.tokenizer.end();
    }
}
