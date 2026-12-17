#include "TVMedia.h"

#include <stdlib.h>
#include <string.h>

// Dolby Vision 7 as 8.1. Profile 7 (Blu-ray) is an HDR10 base layer, an enhancement layer (NAL units of type 63) that
// Apple devices don't decode, and an RPU (type 62) per frame telling how the two make a 12-bit picture. Without the
// enhancement layer it is profile 8.1: the same base layer and RPU, rewritten as dovi_tool's mode 2 does it (MIT,
// quietvoid/dovi_tool, DoviRpu::convert_with_mode(To81)): the residual is switched off and its quantizer parameters
// left out, a full enhancement layer's mapping (which only made sense with the residual) becomes an identity, and the
// display management metadata get profile 8.1's colour coefficients. Its extension blocks (the scene's brightness,
// trims) are kept as they are.

typedef struct { const uint8_t *data; size_t bits, at; int bad; } Bits;
typedef struct { uint8_t *data; size_t capacity, at; int bad; } Out;

static uint64_t get(Bits *b, int count) {
    uint64_t value = 0;
    while (count-- > 0) {
        if (b->at >= b->bits) { b->bad = 1; return 0; }
        value = value << 1 | ((b->data[b->at >> 3] >> (7 - (b->at & 7))) & 1);
        b->at++;
    }
    return value;
}

static uint64_t get_ue(Bits *b) {
    int zeros = 0;
    while (!get(b, 1)) if (b->bad || ++zeros > 32) { b->bad = 1; return 0; }
    return ((uint64_t)1 << zeros) - 1 + get(b, zeros);
}

static int64_t get_se(Bits *b) {
    uint64_t code = get_ue(b);
    return code & 1 ? (int64_t)((code + 1) >> 1) : -(int64_t)(code >> 1);
}

static void put(Out *o, uint64_t value, int count) {
    while (count-- > 0) {
        if (o->at >= o->capacity * 8) { o->bad = 1; return; }
        uint8_t *byte = o->data + (o->at >> 3);
        int shift = 7 - (int)(o->at & 7);
        if (shift == 7) *byte = 0;
        *byte |= (uint8_t)(((value >> count) & 1) << shift);
        o->at++;
    }
}

static void put_ue(Out *o, uint64_t value) {
    int length = 0;
    for (uint64_t rest = value + 1; rest; rest >>= 1) length++;
    put(o, 0, length - 1);
    put(o, value + 1, length);
}

static void put_se(Out *o, int64_t value) { put_ue(o, value > 0 ? 2 * (uint64_t)value - 1 : 2 * (uint64_t)-value); }

/// Copies the bits of `b` between `from` and `to` as they are.
static void copy_bits(Out *o, const Bits *b, size_t from, size_t to) {
    Bits read = *b;
    read.at = from;
    while (read.at < to) {
        int count = to - read.at > 32 ? 32 : (int)(to - read.at);
        put(o, get(&read, count), count);
    }
}

/// Dolby's RPU checksum: CRC-32/MPEG-2.
static uint32_t rpu_crc(const uint8_t *data, size_t size) {
    uint32_t crc = 0xffffffff;
    for (size_t i = 0; i < size; i++) {
        crc ^= (uint32_t)data[i] << 24;
        for (int bit = 0; bit < 8; bit++) crc = crc & 0x80000000 ? crc << 1 ^ 0x04c11db7 : crc << 1;
    }
    return crc;
}

/// A profile 7 RPU (`rpu`: the 0x19 prefix to the 0x80 end, emulation prevention removed) as profile 8.1, into `out`.
/// Returns its size, 0 when it isn't profile 7's (it stays as it is), -1 when it can't be read.
static long rpu_p81(const uint8_t *rpu, size_t size, uint8_t *out, size_t capacity) {
    size_t end = size;
    while (end > 0 && rpu[end - 1] == 0) end--;
    if (end < 7 || rpu[0] != 0x19 || rpu[end - 1] != 0x80) return -1;
    const size_t crcAt = end - 5;
    const uint32_t crc = (uint32_t)rpu[crcAt] << 24 | (uint32_t)rpu[crcAt + 1] << 16 | (uint32_t)rpu[crcAt + 2] << 8 | rpu[crcAt + 3];
    if (rpu_crc(rpu + 1, crcAt - 1) != crc) return -1;
    Bits b = {rpu, crcAt * 8, 8, 0};
    Out o = {out, capacity, 0, 0};

    // rpu_data_header: profile 7 is vdr_rpu_profile 1 with a residual from a spatially resampled layer, 12 bits deep.
    unsigned type = (unsigned)get(&b, 6), format = (unsigned)get(&b, 11), profile = (unsigned)get(&b, 4), level = (unsigned)get(&b, 4);
    if (type != 2 || !get(&b, 1) || (format & 0x700) || profile != 1) return b.bad ? -1 : 0;
    unsigned chromaFilter = (unsigned)get(&b, 1), coefType = (unsigned)get(&b, 2);
    uint64_t denom = coefType == 0 ? get_ue(&b) : 0;
    unsigned normalized = (unsigned)get(&b, 2), fullRange = (unsigned)get(&b, 1);
    uint64_t blDepth = get_ue(&b) + 8, elCode = get_ue(&b), vdrDepth = get_ue(&b) + 8;
    unsigned spatial = (unsigned)get(&b, 1), reserved = (unsigned)get(&b, 3), elSpatial = (unsigned)get(&b, 1), noResidual = (unsigned)get(&b, 1);
    unsigned dmPresent = (unsigned)get(&b, 1), usePrevious = (unsigned)get(&b, 1);
    uint64_t previous = usePrevious ? get_ue(&b) : 0;
    if (b.bad || coefType > 1 || denom > 32 || blDepth > 16 || (elCode & 0xff) + 8 > 16) return -1;
    if (!elSpatial || noResidual || vdrDepth != 12) return 0;
    const int coefBits = coefType == 0 ? (int)denom : 32, elDepth = (int)(elCode & 0xff) + 8;
    put(&o, 0x19, 8);
    put(&o, type, 6); put(&o, format, 11); put(&o, profile, 4); put(&o, level, 4); put(&o, 1, 1);
    put(&o, chromaFilter, 1); put(&o, coefType, 2);
    if (coefType == 0) put_ue(&o, denom);
    put(&o, normalized, 2); put(&o, fullRange, 1);
    put_ue(&o, blDepth - 8); put_ue(&o, elCode); put_ue(&o, vdrDepth - 8);
    put(&o, spatial, 1); put(&o, reserved, 3);
    put(&o, 0, 1);   // el_spatial_resampling_filter_flag
    put(&o, 1, 1);   // disable_residual_flag
    put(&o, dmPresent, 1); put(&o, usePrevious, 1);
    if (usePrevious) put_ue(&o, previous);

    // rpu_data_mapping, unless the frame reuses an earlier one (already rewritten).
    if (!usePrevious) {
        const size_t start = b.at;
        get_ue(&b); get_ue(&b); get_ue(&b);   // vdr_rpu_id, mapping_color_space, mapping_chroma_format_idc
        const size_t pivotsAt = b.at;
        int pieces[3];
        for (int c = 0; c < 3; c++) {
            uint64_t pivots = get_ue(&b) + 2;
            if (pivots > 9) return -1;
            pieces[c] = (int)pivots - 1;
            for (uint64_t i = 0; i < pivots; i++) get(&b, (int)blDepth);
        }
        const size_t quantizerAt = b.at;
        if (get(&b, 3) != 0) return -1;   // nlq_method_idc: only the linear dead zone exists
        get(&b, (int)blDepth); get(&b, (int)blDepth);
        get_ue(&b); get_ue(&b);   // num_x_partitions_minus1, num_y_partitions_minus1
        const size_t curvesAt = b.at;
        for (int c = 0; c < 3; c++) {
            for (int piece = 0; piece < pieces[c]; piece++) {
                uint64_t method = get_ue(&b);
                if (method == 0) {
                    uint64_t order = get_ue(&b);
                    if (order > 1 || (order == 0 && get(&b, 1))) return -1;   // linear interpolation: never written
                    for (uint64_t i = 0; i < order + 2; i++) { if (coefType == 0) get_se(&b); get(&b, coefBits); }
                } else if (method == 1) {
                    uint64_t order = get(&b, 2);
                    if (order > 2) return -1;
                    if (coefType == 0) get_se(&b);
                    get(&b, coefBits);
                    for (uint64_t i = 0; i < (order + 1) * 7; i++) { if (coefType == 0) get_se(&b); get(&b, coefBits); }
                } else return -1;
                if (b.bad) return -1;
            }
        }
        const size_t curvesEnd = b.at;
        // A minimal enhancement layer (MEL) adds nothing: every offset and range zero, every maximum exactly one.
        int minimal = coefType == 0;
        for (int c = 0; c < 3; c++) {
            if (get(&b, elDepth) != 0) minimal = 0;
            if (coefType == 0 && get_ue(&b) != 1) minimal = 0;
            if (get(&b, coefBits) != 0) minimal = 0;
            for (int i = 0; i < 2; i++) {   // linear_deadzone_slope, linear_deadzone_threshold
                if (coefType == 0 && get_ue(&b) != 0) minimal = 0;
                if (get(&b, coefBits) != 0) minimal = 0;
            }
        }
        if (b.bad) return -1;
        copy_bits(&o, &b, start, pivotsAt);
        if (minimal) {
            copy_bits(&o, &b, pivotsAt, quantizerAt);
            put_ue(&o, 0); put_ue(&o, 0);
            copy_bits(&o, &b, curvesAt, curvesEnd);
        } else {
            for (int c = 0; c < 3; c++) { put_ue(&o, 0); put(&o, 0, (int)blDepth); put(&o, 1023, (int)blDepth); }
            put_ue(&o, 0); put_ue(&o, 0);
            for (int c = 0; c < 3; c++) {
                put_ue(&o, 0); put_ue(&o, 0); put(&o, 0, 1);   // polynomial, first order, no interpolation
                if (coefType == 0) put_se(&o, 0);
                put(&o, 0, coefBits);
                if (coefType == 0) put_se(&o, 1);
                put(&o, coefType == 0 ? 0 : 0x3f800000, coefBits);   // 1.0
            }
        }
    }

    // vdr_dm_data_payload: its fixed part (absent when compressed) takes profile 8.1's coefficients.
    if (dmPresent) {
        for (int i = 0; i < 3; i++) put_ue(&o, get_ue(&b));   // affected/current_dm_metadata_id, scene_refresh_flag
        if (reserved != 1) {
            static const int16_t yccToRgb[9] = {9574, 0, 13802, 9574, -1540, -5348, 9574, 17610, 0};
            static const uint32_t yccOffsets[3] = {16777216, 134217728, 134217728};
            static const int16_t rgbToLms[9] = {7222, 8771, 390, 2654, 12430, 1300, 0, 422, 15962};
            for (int i = 0; i < 9 + 3 + 9; i++) get(&b, i >= 9 && i < 12 ? 32 : 16);
            for (int i = 0; i < 9; i++) put(&o, (uint16_t)yccToRgb[i], 16);
            for (int i = 0; i < 3; i++) put(&o, yccOffsets[i], 32);
            for (int i = 0; i < 9; i++) put(&o, (uint16_t)rgbToLms[i], 16);
            put(&o, get(&b, 16 + 16 + 16), 16 + 16 + 16);   // signal_eotf, signal_eotf_param0, signal_eotf_param1
            put(&o, get(&b, 32), 32);   // signal_eotf_param2
            put(&o, get(&b, 5), 5);   // signal_bit_depth
            get(&b, 2); put(&o, 0, 2);   // signal_color_space
            put(&o, get(&b, 2 + 2), 2 + 2);   // signal_chroma_format, signal_full_range_flag
            put(&o, get(&b, 12 + 12 + 10), 12 + 12 + 10);   // source_min_pq, source_max_pq, source_diagonal
        }
        put_ue(&o, get_ue(&b));   // num_ext_blocks
    }
    while (b.at & 7) if (get(&b, 1)) return -1;
    while (o.at & 7) put(&o, 0, 1);
    if (b.bad || o.bad) return -1;
    // From here on everything is byte-aligned: the extension blocks (content light, trims, ...) as they are.
    const size_t from = b.at / 8, rest = crcAt - from, at = o.at / 8;
    if (at + rest + 5 + (size - end) > capacity) return -1;
    memcpy(out + at, rpu + from, rest);
    o.at += rest * 8;
    put(&o, rpu_crc(out + 1, at + rest - 1), 32);
    put(&o, 0x80, 8);
    for (size_t i = end; i < size; i++) put(&o, 0, 8);
    return o.bad ? -1 : (long)(o.at / 8);
}

/// A profile 7 RPU NAL unit (header, then the payload with emulation prevention) as 8.1 into `out`; as rpu_p81.
static long nal_p81(const uint8_t *nal, size_t size, uint8_t *out, size_t capacity) {
    if (size < 3) return -1;
    uint8_t *plain = malloc(2 * size + 64);
    if (!plain) return -1;
    uint8_t *converted = plain + size;
    size_t length = 0;
    for (size_t i = 2; i < size; i++) {
        if (i + 2 < size && nal[i] == 0 && nal[i + 1] == 0 && nal[i + 2] == 3) { plain[length++] = 0; plain[length++] = 0; i += 2; }
        else plain[length++] = nal[i];
    }
    long result = rpu_p81(plain, length, converted, size + 64);
    if (result > 0) {
        size_t at = 0;
        int zeros = 0;
        if (capacity < 2) result = -1;
        else { out[at++] = nal[0]; out[at++] = nal[1]; }
        for (long i = 0; i < result && result > 0; i++) {
            if (zeros >= 2 && converted[i] <= 3) {
                if (at >= capacity) { result = -1; break; }
                out[at++] = 3;
                zeros = 0;
            }
            if (at >= capacity) { result = -1; break; }
            out[at++] = converted[i];
            zeros = converted[i] == 0 ? zeros + 1 : 0;
        }
        if (result > 0) result = (long)at;
    }
    free(plain);
    return result;
}

/// Where the next start code (00 00 01) begins at or after `from`; `size` when there is none.
static size_t start_code(const uint8_t *data, size_t size, size_t from) {
    for (size_t i = from; i + 2 < size; i++) {
        if (data[i + 2] > 1) { i += 2; continue; }
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) return i;
    }
    return size;
}

long tvm_dovi_unit_p81(const uint8_t *data, size_t size, int lengthSize, uint8_t *out, size_t capacity) {
    if (lengthSize < 0 || lengthSize > 4) return -1;
    size_t at = 0, read = 0;
    if (!lengthSize) {
        read = start_code(data, size, 0);
        if (read == size) return -1;
        read += 3;
    }
    while (read < size) {
        size_t nal = read, length;
        if (lengthSize) {
            if (size - read < (size_t)lengthSize) return -1;
            length = 0;
            for (int i = 0; i < lengthSize; i++) length = length << 8 | data[read + i];
            nal = read + lengthSize;
            if (length > size - nal) return -1;
            read = nal + length;
        } else {
            size_t next = start_code(data, size, nal);
            read = next == size ? size : next + 3;
            while (next > nal && data[next - 1] == 0) next--;   // the next start code's leading zero
            length = next - nal;
        }
        if (length < 2) continue;
        const int type = (data[nal] >> 1) & 0x3f;
        if (type == 63) continue;   // the enhancement layer
        const size_t prefix = lengthSize ? (size_t)lengthSize : 4;
        if (at + prefix > capacity) return -2;
        long written = 0;
        if (type == 62) {
            written = nal_p81(data + nal, length, out + at + prefix, capacity - at - prefix);
            if (written < 0 && capacity - at - prefix < 2 * length + 64) return -2;
            if (written < 0) continue;   // an RPU that can't be read is left out with the layer it described
        }
        if (written == 0) {
            if (length > capacity - at - prefix) return -2;
            memcpy(out + at + prefix, data + nal, length);
            written = (long)length;
        }
        if (lengthSize && lengthSize < 4 && (uint64_t)written >> (8 * lengthSize)) continue;
        for (size_t i = 0; i < prefix; i++) out[at + i] = lengthSize ? (uint8_t)((uint64_t)written >> (8 * (prefix - 1 - i))) : i == prefix - 1;
        at += prefix + (size_t)written;
    }
    return (long)at;
}

// MARK: FEL detection and layer extraction

// The same access-unit walk `tvm_dovi_unit_p81` does, for reading a unit rather than rewriting it.
typedef struct { const uint8_t *data; size_t size, read; int lengthSize; } Nals;

static int nals_begin(Nals *n, const uint8_t *data, size_t size, int lengthSize) {
    if (lengthSize < 0 || lengthSize > 4) return -1;
    *n = (Nals){data, size, 0, lengthSize};
    if (!lengthSize) {
        n->read = start_code(data, size, 0);
        if (n->read == size) return -1;
        n->read += 3;
    }
    return 0;
}

/// The next NAL unit: 1 with it in `nal`/`length`, 0 at the end, -1 when the unit can't be read.
static int nals_next(Nals *n, const uint8_t **nal, size_t *length) {
    while (n->read < n->size) {
        size_t at = n->read, len;
        if (n->lengthSize) {
            if (n->size - n->read < (size_t)n->lengthSize) return -1;
            len = 0;
            for (int i = 0; i < n->lengthSize; i++) len = len << 8 | n->data[n->read + i];
            at = n->read + n->lengthSize;
            if (len > n->size - at) return -1;
            n->read = at + len;
        } else {
            size_t next = start_code(n->data, n->size, at);
            n->read = next == n->size ? n->size : next + 3;
            while (next > at && n->data[next - 1] == 0) next--;
            len = next - at;
        }
        if (len < 2) continue;
        *nal = n->data + at;
        *length = len;
        return 1;
    }
    return 0;
}

static int nal_type(const uint8_t *nal) { return (nal[0] >> 1) & 0x3f; }

/// Whether an RPU payload (0x19 prefix to 0x80 end, emulation prevention removed) is a minimal layer's: its NLQ
/// parameters carry no residual. 1 minimal, 0 full, -1 unreadable, -2 it reuses an earlier frame's mapping, so
/// this unit alone doesn't say. The parse follows `rpu_p81`'s, which the fixtures pin to dovi_tool's output.
static int rpu_minimal(const uint8_t *rpu, size_t size) {
    size_t end = size;
    while (end > 0 && rpu[end - 1] == 0) end--;
    if (end < 7 || rpu[0] != 0x19 || rpu[end - 1] != 0x80) return -1;
    const size_t crcAt = end - 5;
    const uint32_t crc = (uint32_t)rpu[crcAt] << 24 | (uint32_t)rpu[crcAt + 1] << 16 | (uint32_t)rpu[crcAt + 2] << 8 | rpu[crcAt + 3];
    if (rpu_crc(rpu + 1, crcAt - 1) != crc) return -1;
    Bits b = {rpu, crcAt * 8, 8, 0};
    unsigned type = (unsigned)get(&b, 6), format = (unsigned)get(&b, 11), profile = (unsigned)get(&b, 4);
    get(&b, 4);   // level
    if (type != 2 || !get(&b, 1) || (format & 0x700) || profile != 1) return -1;
    get(&b, 1);   // chroma_resampling_explicit_filter_flag
    unsigned coefType = (unsigned)get(&b, 2);
    uint64_t denom = coefType == 0 ? get_ue(&b) : 0;
    get(&b, 2); get(&b, 1);   // vdr_rpu_normalized_idc, bl_video_full_range_flag
    uint64_t blDepth = get_ue(&b) + 8, elCode = get_ue(&b), vdrDepth = get_ue(&b) + 8;
    get(&b, 1); get(&b, 3);   // spatial_resampling_filter_flag, reserved
    unsigned elSpatial = (unsigned)get(&b, 1), noResidual = (unsigned)get(&b, 1);
    get(&b, 1);   // vdr_dm_metadata_present_flag
    unsigned usePrevious = (unsigned)get(&b, 1);
    if (usePrevious) get_ue(&b);
    if (b.bad || coefType > 1 || denom > 32 || blDepth > 16 || (elCode & 0xff) + 8 > 16) return -1;
    // No residual to compose (already profile 8.1's shape, or a layer that isn't resampled): nothing full here.
    if (!elSpatial || noResidual || vdrDepth != 12) return 1;
    if (usePrevious) return -2;
    const int coefBits = coefType == 0 ? (int)denom : 32, elDepth = (int)(elCode & 0xff) + 8;
    get_ue(&b); get_ue(&b); get_ue(&b);   // vdr_rpu_id, mapping_color_space, mapping_chroma_format_idc
    int pieces[3];
    for (int c = 0; c < 3; c++) {
        uint64_t pivots = get_ue(&b) + 2;
        if (pivots > 9) return -1;
        pieces[c] = (int)pivots - 1;
        for (uint64_t i = 0; i < pivots; i++) get(&b, (int)blDepth);
    }
    if (get(&b, 3) != 0) return -1;   // nlq_method_idc
    get(&b, (int)blDepth); get(&b, (int)blDepth);
    get_ue(&b); get_ue(&b);   // num_x_partitions_minus1, num_y_partitions_minus1
    for (int c = 0; c < 3; c++) {
        for (int piece = 0; piece < pieces[c]; piece++) {
            uint64_t method = get_ue(&b);
            if (method == 0) {
                uint64_t order = get_ue(&b);
                if (order > 1 || (order == 0 && get(&b, 1))) return -1;
                for (uint64_t i = 0; i < order + 2; i++) { if (coefType == 0) get_se(&b); get(&b, coefBits); }
            } else if (method == 1) {
                uint64_t order = get(&b, 2);
                if (order > 2) return -1;
                if (coefType == 0) get_se(&b);
                get(&b, coefBits);
                for (uint64_t i = 0; i < (order + 1) * 7; i++) { if (coefType == 0) get_se(&b); get(&b, coefBits); }
            } else return -1;
            if (b.bad) return -1;
        }
    }
    // A minimal enhancement layer (MEL) adds nothing: every offset and range zero, every maximum exactly one.
    int minimal = coefType == 0;
    for (int c = 0; c < 3; c++) {
        if (get(&b, elDepth) != 0) minimal = 0;
        if (coefType == 0 && get_ue(&b) != 1) minimal = 0;
        if (get(&b, coefBits) != 0) minimal = 0;
        for (int i = 0; i < 2; i++) {
            if (coefType == 0 && get_ue(&b) != 0) minimal = 0;
            if (get(&b, coefBits) != 0) minimal = 0;
        }
    }
    return b.bad ? -1 : minimal;
}

/// An RPU NAL unit's minimal-layer answer, as `rpu_minimal`.
static int nal_rpu_minimal(const uint8_t *nal, size_t size) {
    if (size < 3) return -1;
    uint8_t *plain = malloc(size);
    if (!plain) return -1;
    size_t length = 0;
    for (size_t i = 2; i < size; i++) {
        if (i + 2 < size && nal[i] == 0 && nal[i + 1] == 0 && nal[i + 2] == 3) { plain[length++] = 0; plain[length++] = 0; i += 2; }
        else plain[length++] = nal[i];
    }
    int result = rpu_minimal(plain, length);
    free(plain);
    return result;
}

int tvm_dovi_unit_probe(const uint8_t *data, size_t size, int lengthSize, TVMDolbyVisionProbe *out) {
    *out = (TVMDolbyVisionProbe){0, 0, 0};
    Nals n;
    if (nals_begin(&n, data, size, lengthSize) < 0) return -1;
    const uint8_t *nal;
    size_t length;
    int step;
    while ((step = nals_next(&n, &nal, &length)) > 0) {
        const int type = nal_type(nal);
        if (type == 63 && length >= 4) {
            // The wrapped enhancement-layer unit: a slice (trail, BLA, IDR, CRA) is a picture; its parameter
            // sets alone (a dummy layer, a stream's opening) are not.
            const int inner = nal_type(nal + 2);
            if (inner <= 1 || (inner >= 16 && inner <= 21)) out->enhancementSlice = 1;
        } else if (type == 62) {
            int minimal = nal_rpu_minimal(nal, length);
            if (minimal >= 0) { out->rpu = 1; out->rpuMinimal = minimal; }
        }
    }
    return step < 0 ? -1 : 0;
}

long tvm_dovi_extract_el(const uint8_t *data, size_t size, int lengthSize, uint8_t *out, size_t capacity) {
    Nals n;
    if (nals_begin(&n, data, size, lengthSize) < 0) return -1;
    const uint8_t *nal;
    size_t length, at = 0;
    int step;
    while ((step = nals_next(&n, &nal, &length)) > 0) {
        if (nal_type(nal) != 63 || length <= 2) continue;
        if (at + 4 + (length - 2) > capacity) return -2;
        out[at++] = 0; out[at++] = 0; out[at++] = 0; out[at++] = 1;
        memcpy(out + at, nal + 2, length - 2);
        at += length - 2;
    }
    return step < 0 ? -1 : (long)at;
}

long tvm_dovi_rpu_p81(const uint8_t *data, size_t size, int lengthSize, uint8_t *out, size_t capacity) {
    Nals n;
    if (nals_begin(&n, data, size, lengthSize) < 0) return -1;
    const uint8_t *nal;
    size_t length;
    int step;
    while ((step = nals_next(&n, &nal, &length)) > 0) {
        if (nal_type(nal) != 62) continue;
        long written = nal_p81(nal, length, out, capacity);
        if (written > 0) return written;
        if (written == 0) {   // not profile 7's: it is already the RPU a composed picture carries
            if (length > capacity) return -2;
            memcpy(out, nal, length);
            return (long)length;
        }
        if (capacity < 2 * length + 64) return -2;
        return 0;   // an RPU that can't be read: the composed picture goes without one this frame
    }
    return step < 0 ? -1 : 0;
}

long tvm_dovi_unit_base(const uint8_t *data, size_t size, int lengthSize, uint8_t *out, size_t capacity) {
    Nals n;
    if (nals_begin(&n, data, size, lengthSize) < 0) return -1;
    const uint8_t *nal;
    size_t length, at = 0;
    int step;
    while ((step = nals_next(&n, &nal, &length)) > 0) {
        const int type = nal_type(nal);
        if (type == 62 || type == 63) continue;   // the RPU and the enhancement layer: HDR10 alone
        const size_t prefix = lengthSize ? (size_t)lengthSize : 4;
        if (at + prefix + length > capacity) return -2;
        for (size_t i = 0; i < prefix; i++)
            out[at + i] = lengthSize ? (uint8_t)(length >> (8 * (prefix - 1 - i))) : i == prefix - 1;
        memcpy(out + at + prefix, nal, length);
        at += prefix + length;
    }
    return step < 0 ? -1 : (long)at;
}

// MARK: FEL composition, on the CPU

static float clamp01(float value) { return value < 0 ? 0 : value > 1 ? 1 : value; }

/// One component reshaped by its curve: the piece the sample falls in, its polynomial or regression on all
/// three components. The same steps as `reshape` in DolbyVision.m (libplacebo's), without the colour
/// conversion after them: a profile 7 base is already BT.2020 PQ YCbCr.
static float fel_reshape(const TVMReshaping *curves, int c, const float sig[3]) {
    int pieces = curves->pieces[c];
    if (pieces <= 0) return sig[c];
    float s = sig[c];
    int i = 0;
    while (i < pieces - 1 && s >= curves->pivots[c][i + 1]) i++;
    float r;
    if (curves->method[c][i] == 0) {
        const float *poly = curves->poly[c][i];
        r = (poly[2] * s + poly[1]) * s + poly[0];
    } else {
        const float cross[4] = {sig[0] * sig[1], sig[0] * sig[2], sig[1] * sig[2], sig[0] * sig[1] * sig[2]};
        float a[3] = {sig[0], sig[1], sig[2]}, b[4] = {cross[0], cross[1], cross[2], cross[3]};
        r = curves->mmrConstant[c][i];
        for (int k = 0; k < curves->order[c][i]; k++) {
            const float *w = curves->mmr[c][i][k];
            r += w[0] * a[0] + w[1] * a[1] + w[2] * a[2] + w[3] * b[0] + w[4] * b[1] + w[5] * b[2] + w[6] * b[3];
            for (int j = 0; j < 3; j++) a[j] *= sig[j];
            for (int j = 0; j < 4; j++) b[j] *= cross[j];
        }
    }
    return clamp01(r);
}

void tvm_fel_pixel(const TVMFelMapping *mapping, const float base[3], const float enhancement[3], float out[3]) {
    // Every component is held within its own curve's bounds, also where another one's regression reads it.
    float sig[3];
    for (int c = 0; c < 3; c++) {
        const TVMReshaping *curves = &mapping->curves;
        float lo = curves->pieces[c] > 0 ? curves->pivots[c][0] : 0;
        float hi = curves->pieces[c] > 0 ? curves->pivots[c][curves->pieces[c]] : 1;
        sig[c] = base[c] < lo ? lo : base[c] > hi ? hi : base[c];
    }
    for (int c = 0; c < 3; c++) {
        float value = fel_reshape(&mapping->curves, c, sig);
        if (!mapping->disableResidual && mapping->nlqSlope[c] != 0) {
            // The NLQ inverse (ETSI GS CCM 001): the dead zone around the offset, widened by its threshold,
            // clamped to the range the residual was quantized into. The half-step the spec adds before the
            // slope is in the slope's own units here, as libplacebo has it.
            float delta = enhancement[c] - (float)mapping->nlqOffset[c];
            float residual = delta * mapping->nlqSlope[c];
            if (delta > 0) residual += mapping->nlqThreshold[c];
            else if (delta < 0) residual -= mapping->nlqThreshold[c];
            if (residual > mapping->nlqMax[c]) residual = mapping->nlqMax[c];
            if (residual < -mapping->nlqMax[c]) residual = -mapping->nlqMax[c];
            value += residual;
        }
        out[c] = clamp01(value);
    }
}
