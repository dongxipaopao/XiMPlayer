# Dolby Vision profile 7 (FEL / MEL)

What dual-layer Dolby Vision is, and how this app plays it with both layers. There is no second player engine here:
playback is AVPlayer fed by the repackager (`Sources/TVCore/Remux*.swift`), so composing happens inside the
repackager's transcode pipeline (`Sources/TVMedia/TVMedia.c`, `DolbyVision.m`), not in a separate engine.

## What profile 7 is

Profile 7 is the Dolby Vision format of UHD Blu-ray discs, and of remuxes made from them. One HEVC stream carries:

- **Base layer (BL)**: a complete 4K HEVC Main 10 picture in HDR10 (PQ, BT.2020), compatibility ID 6.
- **Enhancement layer (EL)**: a second, 1080p HEVC stream, wrapped in NAL units of type 63 inside the same access
  units (MakeMKV style), or a stream of its own (a Blu-ray M2TS's PID 0x1015, a second MKV/MP4 track).
- **RPU** (NAL type 62), one per frame: how to predict the 12-bit master from the base layer (a luma polynomial and
  chroma MMR per piece), how to add the enhancement layer (NLQ, a linear dead-zone quantizer), and display
  management metadata.

The RPU's enhancement kind — only there, never in the container's `dvcC` box — tells two layers apart:

- **MEL** (minimal): no residual. Dropping it loses nothing beyond the RPU's mapping.
- **FEL** (full): a residual the base layer lacks (the grade's highlights and colour beyond HDR10's 10 bits).

## Detection

`TVMedia` reads the first RPUs of a profile 7 stream (`probe_dovi_layer`, `tvm_dovi_enhancement`) and records FEL or
MEL (`TVMStream.doviEnhancement`, `Remux.dolbyVisionSource`). A FEL in any of the first eight frames counts. The
layer may be inside the base stream, a separate Blu-ray PID, or a second track; a base layer whose RPUs were
stripped with its layer (a stale profile 7 record on an HDR10 base) is no Dolby Vision and plays as HDR10.

## Composing (Settings › Playback › Full Dolby Vision (FEL), on by default)

Where all of these hold — profile 7 FEL, the switch on, hardware HEVC decode and encode, 10-bit 4:2:0, no larger
than 3840×2160 and no faster than 31 fps — the repackager composes instead of copying:

1. Each access unit is split (`tvm_dovi_layers`): the enhancement layer's NAL units are unwrapped and fed to a
   second HEVC decoder; the RPU is parsed (`tvm_dovi_enhancement`, including frames that reuse the previous
   mapping and frames that carry no residual). A separate layer stream is routed the same way.
2. Base and enhancement pictures are paired by presentation time with their frame's RPU.
3. The GPU composes them (`tvm_compose_fel`, Metal): the RPU's polynomial/MMR prediction from the base layer plus
   the enhancement layer's dequantized residual, upsampled from the layer's size, made 10-bit BT.2020 PQ.
4. The composed picture is re-encoded as HEVC Main10 HDR10 (the source's mastering-display and content-light
   metadata kept, its Dolby Vision metadata dropped — the picture itself now holds what it described), or tone
   mapped to SDR first on a screen that shows no HDR.

A frame whose RPU or enhancement picture can't be read fails the segment. It is never quietly replaced by the base
layer under an FEL name.

## Fallbacks, and what the tags say

The tags and info panel name the path actually taken; the arrow is the truth of it:

| Path | Tag |
|---|---|
| Both layers composed, shown in HDR | `DV P7 FEL` |
| Both layers composed, tone mapped for an SDR screen | `DV P7 FEL→SDR` |
| Base layer + converted RPU (switch off, MEL, too large/fast, no hardware HEVC) | `DV P7 FEL→P8.1` / `DV P7 MEL→P8.1` |
| Base layer alone in HDR (separate layer not composed) | `DV P7 FEL→HDR10` |
| Base layer alone converted to SDR | `DV P7 FEL→SDR` |

`DV P7 FEL` without an arrow is shown only where the plan composed (`Remux.dolbyVisionComposed`).

## Limits, stated plainly

- **Re-encode.** AVPlayer has no API that takes two layers or a 12-bit Dolby Vision picture, so the composed picture
  is baked into a 10-bit HDR10 (or SDR) re-encode. The original grade is in the picture; Dolby Vision display
  management (per-scene trims to the display) does not run on it, and the re-encode costs some quality and battery
  against copying. That is the trade the switch makes; off, the picture is copied as 8.1 untouched.
- **Real-time bounds.** Above 4K or 31 fps, without hardware HEVC, or with the switch off, the file falls back to
  8.1/HDR10/SDR as above. A device that can't keep up will stall rather than silently degrade mid-file.
- **Segmented HLS** (`HLSRemux`) never composes: a segment may begin mid-GOP. Dolby Vision 7 there plays its base
  layer.
- **Direct-play MP4** that AVPlayer opens by itself is not repackaged for its layer; it plays the base layer and is
  tagged `DV P7` (its layer kind is unknown without reading RPUs), never FEL.
- **Downloads** (`Rewrap`) still copy profile 7 as 8.1; composing is a playback path only.
- Chroma prediction reads the base luma averaged over each 2×2 block, and the residual is dequantized per layer
  sample then bilinearly upsampled; both are the standard approximations, not bit-exact Dolby reconstruction.
- The composer evaluates the RPU's MMR prediction and the enhancement layer on every pixel. As upstream
  (jo32/tvbox-silicon PR #7242, whose detection/RPU/split logic this ports) notes, those steps may be subject to
  third-party patent licensing; shipping it is the owner's call.
