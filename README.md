# HLG Convert

A native macOS app that converts one HLG image (Rec. ITU-R BT.2100 HLG, `.HIF` / `.HEIC` / `.HEIF`)
at a time to standard sRGB, for display on any non-HDR monitor.

    ./build.sh                      # creates "build/HLG Convert.app"
    open "build/HLG Convert.app"
    ./build.sh test                 # runs the conversion tests

Needs only Apple's Command Line Tools (macOS 14+). All build output stays in `build/`.

## How the conversion works

1. Decode the raw 10-bit HLG values and turn them into display light (BT.2100, 1000-nit reference).
   HLG reference white (203 nits) becomes sRGB white; dark photos get a lift of at most half a stop.
2. Squeeze colors outside sRGB smoothly into range instead of cutting them off.
3. Leave shadows and midtones alone and roll highlights off smoothly up to the image's own peak.
   This follows local brightness, so texture in clouds, snow and lights is kept.
4. Encode as sRGB at full resolution, with an embedded sRGB profile and the camera metadata.

PNG and TIFF are 16-bit and lossless. JPEG is 8-bit, for smaller files.
sRGB holds less brightness and color range than HLG, so highlights are compressed, not clipped.
