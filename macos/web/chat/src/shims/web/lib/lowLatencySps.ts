// Cascade's own, for WebKit. The simulator helper's H.264 has an SPS without VUI, so it never says
// that no frame is reordered; WebKit's decoder then keeps each decoded frame back until the next one
// arrives (Chromium, where Synara runs, shows it at once). A still screen sends nothing more, so the
// panel had no picture, and without a picture it places no click: no touch reached the device.
// Rewriting each SPS with a VUI that restricts the bitstream (max_num_reorder_frames 0,
// max_dec_frame_buffering 1) has WebKit hand every frame out as it is decoded. Everything else in
// the SPS is kept bit for bit; an SPS that already has a VUI, or that cannot be read, is left alone.

export function withLowLatencySps(payload: Uint8Array): Uint8Array {
  let i = 0;
  const n = payload.length;
  const starts: Array<[number, number]> = [];
  while (i + 3 <= n) {
    if (payload[i] === 0 && payload[i + 1] === 0 && payload[i + 2] === 1) { starts.push([i, i + 3]); i += 3; }
    else if (i + 4 <= n && payload[i] === 0 && payload[i + 1] === 0 && payload[i + 2] === 0 && payload[i + 3] === 1) { starts.push([i, i + 4]); i += 4; }
    else i += 1;
  }
  if (starts.length === 0) return payload;
  let changed = false;
  const out: Uint8Array[] = [];
  for (let k = 0; k < starts.length; k++) {
    const [prefixStart, nalStart] = starts[k]!;
    const end = k + 1 < starts.length ? starts[k + 1]![0] : n;
    const prefix = payload.subarray(prefixStart, nalStart);
    let nal = payload.subarray(nalStart, end);
    if (nal.length > 0 && (nal[0]! & 0x1f) === 7) {
      const rewritten = rewriteSps(nal);
      if (rewritten) { nal = rewritten; changed = true; }
    }
    out.push(prefix, nal);
  }
  if (!changed) return payload;
  const total = out.reduce((s, a) => s + a.length, 0);
  const result = new Uint8Array(total);
  let o = 0;
  for (const a of out) { result.set(a, o); o += a.length; }
  return result;
}

function rewriteSps(nal: Uint8Array): Uint8Array | null {
  // RBSP without emulation prevention bytes.
  const rbsp: number[] = [];
  for (let i = 1; i < nal.length; i++) {
    if (i + 2 < nal.length && nal[i] === 0 && nal[i + 1] === 0 && nal[i + 2] === 3) { rbsp.push(0, 0); i += 2; continue; }
    rbsp.push(nal[i]);
  }
  let bit = 0;
  const total = rbsp.length * 8;
  const u = (count: number): number => { let v = 0; for (let c = 0; c < count; c++) { if (bit >= total) throw new Error("short"); v = (v << 1) | ((rbsp[bit >> 3]! >> (7 - (bit & 7))) & 1); bit++; } return v >>> 0; };
  const ue = (): number => { let zeros = 0; while (u(1) === 0) { zeros++; if (zeros > 31) throw new Error("ue"); } return zeros ? ((1 << zeros) - 1 + u(zeros)) >>> 0 : 0; };
  const se = (): number => { const k = ue(); return k & 1 ? (k + 1) / 2 : -(k / 2); };
  try {
    const profile = u(8); u(8); u(8); ue();
    if ([100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].includes(profile)) {
      const chroma = ue(); if (chroma === 3) u(1);
      ue(); ue(); u(1);
      if (u(1)) {
        for (let s = 0; s < (chroma !== 3 ? 8 : 12); s++) {
          if (u(1)) { let last = 8, next = 8; for (let j = 0; j < (s < 6 ? 16 : 64); j++) { if (next !== 0) next = (last + se() + 256) % 256; last = next === 0 ? last : next; } }
        }
      }
    }
    ue();
    const pocType = ue();
    if (pocType === 0) ue();
    else if (pocType === 1) { u(1); se(); se(); const cycle = ue(); for (let c = 0; c < cycle; c++) se(); }
    ue(); u(1); ue(); ue();
    if (!u(1)) u(1);
    u(1);
    if (u(1)) { ue(); ue(); ue(); ue(); }
    const vuiAt = bit;
    if (u(1)) return null; // VUI already there: leave it.
    // Bits up to the VUI flag, then a VUI that only restricts the bitstream.
    const bits: number[] = [];
    for (let b = 0; b < vuiAt; b++) bits.push((rbsp[b >> 3]! >> (7 - (b & 7))) & 1);
    const put = (v: number, count: number) => { for (let c = count - 1; c >= 0; c--) bits.push((v >> c) & 1); };
    const putUe = (v: number) => { const x = v + 1; const len = 32 - Math.clz32(x); put(0, len - 1); put(x, len); };
    put(1, 1);          // vui_parameters_present_flag
    put(0, 1);          // aspect_ratio_info_present_flag
    put(0, 1);          // overscan_info_present_flag
    put(0, 1);          // video_signal_type_present_flag
    put(0, 1);          // chroma_loc_info_present_flag
    put(0, 1);          // timing_info_present_flag
    put(0, 1);          // nal_hrd_parameters_present_flag
    put(0, 1);          // vcl_hrd_parameters_present_flag
    put(0, 1);          // pic_struct_present_flag
    put(1, 1);          // bitstream_restriction_flag
    put(1, 1);          // motion_vectors_over_pic_boundaries_flag
    putUe(0);           // max_bytes_per_pic_denom
    putUe(0);           // max_bits_per_mb_denom
    putUe(16);          // log2_max_mv_length_horizontal
    putUe(16);          // log2_max_mv_length_vertical
    putUe(0);           // max_num_reorder_frames
    putUe(1);           // max_dec_frame_buffering
    put(1, 1);          // rbsp_stop_one_bit
    while (bits.length % 8) bits.push(0);
    const body: number[] = [];
    for (let b = 0; b < bits.length; b += 8) { let v = 0; for (let c = 0; c < 8; c++) v = (v << 1) | bits[b + c]!; body.push(v); }
    // Emulation prevention back in.
    const out: number[] = [nal[0]!];
    let zeros = 0;
    for (const byte of body) {
      if (zeros >= 2 && byte <= 3) { out.push(3); zeros = 0; }
      out.push(byte);
      zeros = byte === 0 ? zeros + 1 : 0;
    }
    return new Uint8Array(out);
  } catch {
    return null;
  }
}
