# Mediabox operations

All 31 operations and the supported formats. The short version is the [README](../README.md).

## Operations

**31 operations across 6 categories:**

### Audio
- Remove audio from video
- Extract audio to separate file
- Replace audio track
- Add audio layer (mix/overlay)
- Normalize volume
- Convert audio format (MP3, WAV, AAC, etc.)
- Adjust volume (boost or reduce)
- Remove silence
- Enhance audio (denoise, EQ, normalize)

### Format
- Change container (MP4, MOV, MKV): fast, no re-encoding
- Compress video (quality presets; WebM files come out as MP4)
- Convert to ProRes
- Resize video (4K, 1080p, 720p, 480p, 360p, or custom)
- Create proxy: low-res copies for smoother editing (WebM files come out as MP4)

### Edit
- Trim (start to end time)
- Change speed (0.1x to 100x)
- Reverse
- Rotate (90, 180, 270)
- Flip / Mirror
- Crop to vertical (16:9 to 9:16)
- Black & White

### Split
- Split into X equal parts
- Split by duration (X seconds each)
- Split by file size (X MB each)

### Export
- Extract frames (by count, interval, or frame number)
- Create GIF
- Video summary (condense to short preview)
- Contact sheet (grid of thumbnails)

### Overlay
- Merge videos (combine multiple files)
- Burn subtitles (.srt hardcoded into video): needs `brew install ffmpeg-full`, because the regular Homebrew ffmpeg leaves this feature out
- Picture-in-Picture (with position and size options)

## Supported formats

**Video:** MP4, MOV, MKV, AVI, WebM, M4V
**Audio:** MP3, WAV, AAC, M4A, FLAC, OGG
