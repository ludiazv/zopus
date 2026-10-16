//! Explicit source-file accounting for the vendored libopus 1.6.1 tree
//! (third_party/opus/), per spec S3/S4.
//!
//! Every .c and .s file in the tree appears in exactly one of:
//!   - a build group: core, x86_sse2, x86_sse4_1, x86_avx2, aarch64_neon
//!   - the `excluded` list, with a one-line reason
//!
//! The build script walks the tree at configure time and fails the build if
//! any .c/.s file is in neither (S3).
//!
//! Group contents follow the upstream build files (opus_sources.mk,
//! celt_sources.mk, silk_sources.mk, CMakeLists.txt) for a floating-point
//! build, restricted to the encode/decode API (spec S4).

const std = @import("std");

/// X1: x86 SIMD level derived from the target CPU model.
/// Feature names verified with `zig build-exe --show-builtin -mcpu=...`
/// for the installed Zig 0.17.0.
pub const X86Level = enum { none, sse2, sse4_1, avx2 };

/// Overall SIMD level for a resolved target.
pub const Level = enum { none, x86_sse2, x86_sse4_1, x86_avx2, aarch64_neon };

/// X1 (spec, unchanged). v4 selects avx2 because v4 includes AVX2 and FMA
/// (X4 fallback). Verified: x86_64_v3 and x86_64_v4 both carry .avx2 and
/// .fma; x86_64_v2 carries .sse4_1 but no .avx2; baseline carries only sse/sse2.
pub fn selectX86Level(cpu: std.Target.Cpu) X86Level {
    return if (cpu.arch != .x86_64)
        .none
    else if (std.Target.Cpu.hasAll(cpu, .x86, &.{ .avx2, .fma }))
        .avx2
    else if (std.Target.Cpu.has(cpu, .x86, .sse4_1))
        .sse4_1
    else
        .sse2;
}

/// Selects the overall level. `-Dsimd=off` (simd_enabled == false) yields
/// .none (B10). aarch64 always uses the NEON group (X5); any other
/// architecture compiles no SIMD group.
pub fn selectLevel(target: std.Target, simd_enabled: bool) Level {
    if (!simd_enabled) return .none;
    return switch (target.cpu.arch) {
        .x86_64 => switch (selectX86Level(target.cpu)) {
            .none => unreachable, // cannot happen: arch is x86_64
            .sse2 => .x86_sse2,
            .sse4_1 => .x86_sse4_1,
            .avx2 => .x86_avx2,
        },
        .aarch64 => .aarch64_neon,
        else => .none,
    };
}

/// X2: a level includes every group below it. Returns the x86 groups to
/// compile for the selected level (empty for .none / non-x86).
pub fn x86GroupsForLevel(level: Level) []const []const u8 {
    return switch (level) {
        .none, .aarch64_neon => &.{},
        .x86_sse2 => &.{ "x86_sse2" },
        .x86_sse4_1 => &.{ "x86_sse2", "x86_sse4_1" },
        .x86_avx2 => &.{ "x86_sse2", "x86_sse4_1", "x86_avx2" },
    };
}

pub fn usesAarch64Neon(level: Level) bool {
    return level == .aarch64_neon;
}

// ---------------------------------------------------------------------------
// Build groups. Paths are relative to third_party/opus/.
// ---------------------------------------------------------------------------

/// Encoder, decoder, and shared CELT and SILK code (float).
/// = upstream OPUS_SOURCES (minus multistream/projection, which are
/// standalone public API entry points not referenced by the encoder or
/// decoder; repacketizer.c is kept because opus_encoder.c calls
/// opus_packet_pad and opus_repacketizer_* unconditionally) +
/// OPUS_SOURCES_FLOAT + CELT_SOURCES + SILK_SOURCES + SILK_SOURCES_FLOAT.
pub const core: []const []const u8 = &.{
    // src/
    "src/opus.c",
    "src/opus_decoder.c",
    "src/opus_encoder.c",
    "src/extensions.c",
    "src/repacketizer.c",
    "src/mapping_matrix.c",
    "src/analysis.c",
    "src/mlp.c",
    "src/mlp_data.c",
    // celt/
    "celt/bands.c",
    "celt/celt.c",
    "celt/celt_decoder.c",
    "celt/celt_encoder.c",
    "celt/celt_lpc.c",
    "celt/cwrs.c",
    "celt/entcode.c",
    "celt/entdec.c",
    "celt/entenc.c",
    "celt/kiss_fft.c",
    "celt/laplace.c",
    "celt/mathops.c",
    "celt/mdct.c",
    "celt/modes.c",
    "celt/pitch.c",
    "celt/quant_bands.c",
    "celt/rate.c",
    "celt/vq.c",
    // silk/
    "silk/A2NLSF.c",
    "silk/CNG.c",
    "silk/HP_variable_cutoff.c",
    "silk/LPC_analysis_filter.c",
    "silk/LPC_fit.c",
    "silk/LPC_inv_pred_gain.c",
    "silk/LP_variable_cutoff.c",
    "silk/NLSF2A.c",
    "silk/NLSF_VQ.c",
    "silk/NLSF_VQ_weights_laroia.c",
    "silk/NLSF_decode.c",
    "silk/NLSF_del_dec_quant.c",
    "silk/NLSF_encode.c",
    "silk/NLSF_stabilize.c",
    "silk/NLSF_unpack.c",
    "silk/NSQ.c",
    "silk/NSQ_del_dec.c",
    "silk/PLC.c",
    "silk/VAD.c",
    "silk/VQ_WMat_EC.c",
    "silk/ana_filt_bank_1.c",
    "silk/biquad_alt.c",
    "silk/bwexpander.c",
    "silk/bwexpander_32.c",
    "silk/check_control_input.c",
    "silk/code_signs.c",
    "silk/control_SNR.c",
    "silk/control_audio_bandwidth.c",
    "silk/control_codec.c",
    "silk/debug.c",
    "silk/dec_API.c",
    "silk/decode_core.c",
    "silk/decode_frame.c",
    "silk/decode_indices.c",
    "silk/decode_parameters.c",
    "silk/decode_pitch.c",
    "silk/decode_pulses.c",
    "silk/decoder_set_fs.c",
    "silk/enc_API.c",
    "silk/encode_indices.c",
    "silk/encode_pulses.c",
    "silk/gain_quant.c",
    "silk/init_decoder.c",
    "silk/init_encoder.c",
    "silk/inner_prod_aligned.c",
    "silk/interpolate.c",
    "silk/lin2log.c",
    "silk/log2lin.c",
    "silk/pitch_est_tables.c",
    "silk/process_NLSFs.c",
    "silk/quant_LTP_gains.c",
    "silk/resampler.c",
    "silk/resampler_down2.c",
    "silk/resampler_down2_3.c",
    "silk/resampler_private_AR2.c",
    "silk/resampler_private_IIR_FIR.c",
    "silk/resampler_private_down_FIR.c",
    "silk/resampler_private_up2_HQ.c",
    "silk/resampler_rom.c",
    "silk/shell_coder.c",
    "silk/sigm_Q15.c",
    "silk/sort.c",
    "silk/stereo_LR_to_MS.c",
    "silk/stereo_MS_to_LR.c",
    "silk/stereo_decode_pred.c",
    "silk/stereo_encode_pred.c",
    "silk/stereo_find_predictor.c",
    "silk/stereo_quant_pred.c",
    "silk/sum_sqr_shift.c",
    "silk/table_LSF_cos.c",
    "silk/tables_LTP.c",
    "silk/tables_NLSF_CB_NB_MB.c",
    "silk/tables_NLSF_CB_WB.c",
    "silk/tables_gain.c",
    "silk/tables_other.c",
    "silk/tables_pitch_lag.c",
    "silk/tables_pulses_per_block.c",
    // silk/float/ (SILK_SOURCES_FLOAT)
    "silk/float/LPC_analysis_filter_FLP.c",
    "silk/float/LPC_inv_pred_gain_FLP.c",
    "silk/float/LTP_analysis_filter_FLP.c",
    "silk/float/LTP_scale_ctrl_FLP.c",
    "silk/float/apply_sine_window_FLP.c",
    "silk/float/autocorrelation_FLP.c",
    "silk/float/burg_modified_FLP.c",
    "silk/float/bwexpander_FLP.c",
    "silk/float/corrMatrix_FLP.c",
    "silk/float/encode_frame_FLP.c",
    "silk/float/energy_FLP.c",
    "silk/float/find_LPC_FLP.c",
    "silk/float/find_LTP_FLP.c",
    "silk/float/find_pitch_lags_FLP.c",
    "silk/float/find_pred_coefs_FLP.c",
    "silk/float/inner_product_FLP.c",
    "silk/float/k2a_FLP.c",
    "silk/float/noise_shape_analysis_FLP.c",
    "silk/float/pitch_analysis_core_FLP.c",
    "silk/float/process_gains_FLP.c",
    "silk/float/regularize_correlations_FLP.c",
    "silk/float/residual_energy_FLP.c",
    "silk/float/scale_copy_vector_FLP.c",
    "silk/float/scale_vector_FLP.c",
    "silk/float/schur_FLP.c",
    "silk/float/sort_FLP.c",
    "silk/float/warped_autocorrelation_FLP.c",
    "silk/float/wrappers_FLP.c",
};

/// Upstream CELT_SOURCES_SSE2. In a float build pitch_sse2.c contains only
/// Upstream CELT_SOURCES_SSE2 + the SSE1 file CELT_SOURCES_SSE
/// (celt/x86/pitch_sse.c). The SSE1 file is required even at the SSE2
/// level and above: in the float build the dispatch macros map
/// xcorr_kernel / celt_inner_prod / dual_inner_prod to the plain-SSE
/// implementations (there are no SSE2 variants of them), and upstream
/// compiles pitch_sse.c whenever OPUS_X86_MAY_HAVE_SSE is defined, which
/// is the default for every x86_64 build. Plain SSE is in the x86_64
/// baseline, so no extra flags are needed.
/// pitch_sse2.c is fixed-point only (compiles to nothing in the float
/// build); vq_sse2.c provides op_pvq_search_sse2.
pub const x86_sse2: []const []const u8 = &.{
    "celt/x86/pitch_sse.c",
    "celt/x86/pitch_sse2.c",
    "celt/x86/vq_sse2.c",
};

/// Upstream CELT_SOURCES_SSE4_1 + SILK_SOURCES_SSE4_1 (float build).
/// The two celt/x86 SSE4.1 files contain only fixed-point code in this tree
/// and compile to nothing; the silk/x86 files provide the float-build
/// SSE4.1 kernels.
pub const x86_sse4_1: []const []const u8 = &.{
    "celt/x86/celt_lpc_sse4_1.c",
    "celt/x86/pitch_sse4_1.c",
    "silk/x86/NSQ_sse4_1.c",
    "silk/x86/NSQ_del_dec_sse4_1.c",
    "silk/x86/VAD_sse4_1.c",
    "silk/x86/VQ_WMat_EC_sse4_1.c",
};

/// Upstream CELT_SOURCES_AVX2 + SILK_SOURCES_AVX2 + SILK_SOURCES_FLOAT_AVX2.
pub const x86_avx2: []const []const u8 = &.{
    "celt/x86/pitch_avx.c",
    "silk/x86/NSQ_del_dec_avx2.c",
    "silk/float/x86/inner_product_FLP_avx2.c",
};

/// Upstream CELT_SOURCES_ARM_NEON_INTR + SILK_SOURCES_ARM_NEON_INTR.
/// No .s files are selected for aarch64 (X5); NE10 and asm files are
/// excluded.
pub const aarch64_neon: []const []const u8 = &.{
    "celt/arm/celt_neon_intr.c",
    "celt/arm/pitch_neon_intr.c",
    "silk/arm/biquad_alt_neon_intr.c",
    "silk/arm/LPC_inv_pred_gain_neon_intr.c",
    "silk/arm/NSQ_del_dec_neon_intr.c",
    "silk/arm/NSQ_neon.c",
};

/// Per-group C compiler flags (X3, confirmed against upstream CMakeLists.txt):
/// - x86_sse2: none (upstream uses -msse2, a no-op on x86_64 where SSE2 is
///   baseline)
/// - x86_sse4_1: -msse4.1
/// - x86_avx2: -mavx2 -mfma -mavx (upstream's exact AVX2_FLAGS; -mavx is
///   implied by -mavx2)
/// - aarch64_neon: none (intrinsics; NEON is in the aarch64 baseline)
pub fn flagsForGroup(group: []const u8) []const []const u8 {
    if (std.mem.eql(u8, group, "x86_sse4_1")) return &.{ "-msse4.1" };
    if (std.mem.eql(u8, group, "x86_avx2")) return &.{ "-mavx2", "-mfma", "-mavx" };
    // x86_sse2 and aarch64_neon: no extra flags (see comment above).
    return &.{};
}

pub fn filesForGroup(group: []const u8) []const []const u8 {
    if (std.mem.eql(u8, group, "core")) return core;
    if (std.mem.eql(u8, group, "x86_sse2")) return x86_sse2;
    if (std.mem.eql(u8, group, "x86_sse4_1")) return x86_sse4_1;
    if (std.mem.eql(u8, group, "x86_avx2")) return x86_avx2;
    if (std.mem.eql(u8, group, "aarch64_neon")) return aarch64_neon;
    std.debug.panic("unknown group {s}", .{group});
}

/// All grouped files (used by the S3 accounting check).
pub const allGroups = .{
    .{ "core", core },
    .{ "x86_sse2", x86_sse2 },
    .{ "x86_sse4_1", x86_sse4_1 },
    .{ "x86_avx2", x86_avx2 },
    .{ "aarch64_neon", aarch64_neon },
};

// ---------------------------------------------------------------------------
// Excluded files, each with a one-line reason (S3/S4).
// ---------------------------------------------------------------------------

pub const excluded: []const struct { []const u8, []const u8 } = &.{
    // --- 32-bit ARM / NE10 / RTCD (celt) ---
    .{ "celt/arm/arm_celt_map.c", "RTCD dispatch map; RTCD is disabled (X6)" },
    .{ "celt/arm/armcpu.c", "RTCD CPU detection; RTCD is disabled (X6)" },
    .{ "celt/arm/celt_fft_ne10.c", "NE10 backend; excluded (S4, X6)" },
    .{ "celt/arm/celt_mdct_ne10.c", "NE10 backend; excluded (S4, X6)" },
    .{ "celt/arm/celt_pitch_xcorr_arm.s", "32-bit ARM assembly; not built for aarch64 (S4)" },
    .{ "celt/arm/celt_pitch_xcorr_arm-gnu.S", "32-bit ARM assembly (GNU as, 1.6.1 rename); not built for aarch64 (S4)" },
    .{ "celt/x86/x86_celt_map.c", "RTCD dispatch map; RTCD is disabled (X6)" },
    .{ "celt/x86/x86cpu.c", "RTCD CPU detection; RTCD is disabled (X6)" },
    // --- demos and tools (celt) ---
    .{ "celt/opus_custom_demo.c", "custom-modes demo tool; CUSTOM_MODES off (S4)" },
    // --- upstream unit tests (celt) ---
    .{ "celt/tests/test_unit_cwrs32.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_dft.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_entropy.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_laplace.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_mini_kfft.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_mathops.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_mdct.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_rotation.c", "upstream unit test (S4)" },
    .{ "celt/tests/test_unit_types.c", "upstream unit test (S4)" },
    .{ "celt/mini_kfft.c", "standalone kiss-fft helper #included by upstream tools/tests only (celt/tests/test_unit_mini_kfft.c, src/qext_compare.c, dnn/dump_data.c, dnn/dred_compare.c); in no upstream library list (S4)" },
    // --- CMake feature-detection helpers ---
    .{ "cmake/cpu_info_by_asm.c", "CMake CPU detection helper (S4: tools)" },
    .{ "cmake/cpu_info_by_c.c", "CMake CPU detection helper (S4: tools)" },
    .{ "cmake/vla.c", "CMake VLA feature-detection helper (S4: tools)" },
    // --- DNN / deep PLC / DRED / OSCE (S4) ---
    .{ "dnn/arm/arm_dnn_map.c", "DNN RTCD dispatch map; DNN disabled (S4)" },
    .{ "dnn/arm/nnet_dotprod.c", "DNN dotprod kernels; DNN disabled (S4)" },
    .{ "dnn/arm/nnet_neon.c", "DNN NEON kernels; DNN disabled (S4)" },
    .{ "dnn/bbwenet_data.c", "BBWENet weights; OSCE/BWE excluded (S4)" },
    .{ "dnn/burg.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/bwe_demo.c", "upstream tool; DRED/BWE excluded (S4)" },
    .{ "dnn/dred_coding.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dred_compare.c", "upstream tool; DRED excluded (S4)" },
    .{ "dnn/dred_decoder.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dred_encoder.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dred_rdovae_dec.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dred_rdovae_dec_data.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dred_rdovae_enc.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dred_rdovae_enc_data.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dred_rdovae_stats_data.c", "DRED source; DRED disabled (S4)" },
    .{ "dnn/dump_data.c", "OSCE training-data dump tool (S4: tools)" },
    .{ "dnn/fargan.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/fargan_data.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/fargan_demo.c", "deep PLC demo tool (S4: tools)" },
    .{ "dnn/freq.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/lace_data.c", "OSCE source; OSCE disabled (S4)" },
    .{ "dnn/lossgen.c", "lossgen training tool (S4: tools)" },
    .{ "dnn/lossgen_data.c", "lossgen training tool (S4: tools)" },
    .{ "dnn/lossgen_demo.c", "lossgen demo tool (S4: tools)" },
    .{ "dnn/lpcnet_enc.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/lpcnet_plc.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/lpcnet_tables.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/nndsp.c", "OSCE source; OSCE disabled (S4)" },
    .{ "dnn/nnet.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/nnet_default.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/nolace_data.c", "OSCE source; OSCE disabled (S4)" },
    .{ "dnn/osce.c", "OSCE source; OSCE disabled (S4)" },
    .{ "dnn/osce_features.c", "OSCE source; OSCE disabled (S4)" },
    .{ "dnn/parse_lpcnet_weights.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/pitchdnn.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/pitchdnn_data.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/plc_data.c", "deep PLC (LPCNet) source; deep PLC disabled (S4)" },
    .{ "dnn/write_lpcnet_weights.c", "LPCNet weight-writing tool (S4: tools)" },
    .{ "dnn/x86/nnet_avx2.c", "DNN AVX2 kernels; DNN disabled (S4)" },
    .{ "dnn/x86/nnet_sse2.c", "DNN SSE2 kernels; DNN disabled (S4)" },
    .{ "dnn/x86/nnet_sse4_1.c", "DNN SSE4.1 kernels; DNN disabled (S4)" },
    .{ "dnn/x86/x86_dnn_map.c", "DNN RTCD dispatch map; DNN disabled (S4)" },
    // --- documentation ---
    .{ "doc/trivial_example.c", "documentation example (S4: tools)" },
    // --- fixed-point (S4) ---
    .{ "silk/fixed/LTP_analysis_filter_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/LTP_scale_ctrl_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/apply_sine_window_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/arm/warped_autocorrelation_FIX_neon_intr.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/autocorr_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/burg_modified_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/corrMatrix_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/encode_frame_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/find_LPC_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/find_LTP_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/find_pitch_lags_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/find_pred_coefs_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/k2a_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/k2a_Q16_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/noise_shape_analysis_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/pitch_analysis_core_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/process_gains_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/regularize_correlations_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/residual_energy16_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/residual_energy_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/schur64_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/schur_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/vector_ops_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/warped_autocorrelation_FIX.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/x86/burg_modified_FIX_sse4_1.c", "fixed-point; float build only (S4)" },
    .{ "silk/fixed/x86/vector_ops_FIX_sse4_1.c", "fixed-point; float build only (S4)" },
    // --- multistream / projection (S4) ---
    .{ "src/opus_multistream.c", "multistream API; standalone, not referenced by encoder/decoder (S4)" },
    .{ "src/opus_multistream_decoder.c", "multistream API; standalone, not referenced by encoder/decoder (S4)" },
    .{ "src/opus_multistream_encoder.c", "multistream API; standalone, not referenced by encoder/decoder (S4)" },
    .{ "src/opus_projection_decoder.c", "projection API; standalone, not referenced by encoder/decoder (S4)" },
    .{ "src/opus_projection_encoder.c", "projection API; standalone, not referenced by encoder/decoder (S4)" },
    // --- tools (S4) ---
    .{ "src/opus_compare.c", "bitrate-comparison tool (S4: tools)" },
    .{ "src/opus_demo.c", "demo CLI tool (S4: tools)" },
    .{ "src/qext_compare.c", "upstream tool; QEXT excluded (S4)" },
    .{ "src/repacketizer_demo.c", "repacketizer demo tool (S4: tools)" },
    // --- RTCD (silk) ---
    .{ "silk/arm/arm_silk_map.c", "RTCD dispatch map; RTCD is disabled (X6)" },
    .{ "silk/x86/x86_silk_map.c", "RTCD dispatch map; RTCD is disabled (X6)" },
    // --- upstream tests ---
    .{ "silk/tests/test_unit_LPC_inv_pred_gain.c", "upstream unit test (S4)" },
    .{ "tests/opus_encode_regressions.c", "upstream test (S4)" },
    .{ "tests/test_opus_api.c", "upstream test (S4)" },
    .{ "tests/test_opus_custom.c", "upstream test; custom API excluded (S4)" },
    .{ "tests/test_opus_decode.c", "upstream test (S4)" },
    .{ "tests/test_opus_dred.c", "upstream test; DRED disabled (S4)" },
    .{ "tests/test_opus_encode.c", "upstream test (S4)" },
    .{ "tests/test_opus_extensions.c", "upstream test (S4)" },
    .{ "tests/test_opus_padding.c", "upstream test (S4)" },
    .{ "tests/test_opus_projection.c", "upstream test; projection excluded (S4)" },
};