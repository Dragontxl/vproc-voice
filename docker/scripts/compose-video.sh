#!/bin/bash

set -e

export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"

echo "=== Phase 6: Video Composition ==="
echo "Task ID: $TASK_ID"
echo "Output FPS: $OUTPUT_FPS"

WORK_DIR="/tmp/$TASK_ID"
mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

LOG_FILE="/tmp/compose-video.log"
exec 1> >(tee -a "$LOG_FILE")
exec 2>&1

echo "Downloading analysis result..."
aws s3 cp "s3://$R2_BUCKET_NAME/${TASK_ID}/analysis_result.json" "./analysis_result.json" \
    --endpoint-url "$R2_ENDPOINT_URL"

OUTPUT_FPS_VALUE="${OUTPUT_FPS:-24}"
if ! echo "$OUTPUT_FPS_VALUE" | grep -Eq '^[0-9]+$' || [ "$OUTPUT_FPS_VALUE" -lt 1 ]; then
    OUTPUT_FPS_VALUE=24
fi

# 每个镜头的目标时长 = 原视频镜头时长（analysis_result 的 start_time/end_time），
# 生成的视频按该时长裁剪/末帧补齐，成片总时长与原片一致。
python3 << 'PY_DUR'
import json

def parse_tc(v):
    s = str(v or '00:00:00.000').strip().replace(',', '.')
    parts = s.split(':')
    try:
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
        if len(parts) == 2:
            return int(parts[0]) * 60 + float(parts[1])
        return float(s)
    except ValueError:
        return 0.0

with open('./analysis_result.json', 'r', encoding='utf-8') as f:
    data = json.load(f)
storyboards = data.get('storyboards', []) or []
with open('./shot_durations.txt', 'w', encoding='utf-8') as out:
    for i, sb in enumerate(storyboards):
        start = parse_tc(sb.get('start_time'))
        end = parse_tc(sb.get('end_time'))
        dur = max(0.05, end - start)
        out.write(f"{i}\t{dur:.3f}\n")
print(f"Computed target durations for {len(storyboards)} shots")
PY_DUR

SHOT_COUNT=$(wc -l < ./shot_durations.txt | tr -d ' ')
echo "Found $SHOT_COUNT shots to compose"

rm -rf ./downloaded_shots ./mixed
mkdir -p ./downloaded_shots ./mixed
rm -f ./concat_inputs.txt

echo "Downloading and preparing generated shots..."
for i in $(seq 0 $((SHOT_COUNT - 1))); do
    TARGET=$(awk -v idx="$i" '$1 == idx { print $2; exit }' ./shot_durations.txt)
    if [ -z "$TARGET" ]; then
        TARGET="0.05"
    fi
    echo "Processing shot $i (target=${TARGET}s)..."

    aws s3 cp "s3://$R2_BUCKET_NAME/${TASK_ID}/generated_shots/shot_${i}.mp4" "./downloaded_shots/shot_${i}.mp4" \
        --endpoint-url "$R2_ENDPOINT_URL" || true

    GEN="./downloaded_shots/shot_${i}.mp4"
    if [ ! -f "$GEN" ] || [ ! -s "$GEN" ]; then
        echo "Warning: Shot $i generated video missing or empty, will skip"
        continue
    fi

    # TTS 音轨：有台词镜头使用 generate 阶段发布的 whisper 对齐音轨，无台词镜头用静音
    TTS="./downloaded_shots/shot_${i}.wav"
    rm -f "$TTS"
    aws s3 cp "s3://$R2_BUCKET_NAME/${TASK_ID}/tts_audio/shot_${i}.wav" "$TTS" \
        --endpoint-url "$R2_ENDPOINT_URL" || true

    if [ -f "$TTS" ] && [ "$(wc -c < "$TTS")" -gt 44 ]; then
        AUDIO_INPUT="$TTS"
        echo "  Shot $i: using TTS audio track"
    else
        rm -f "$TTS"
        AUDIO_INPUT="anullsrc"
        echo "  Shot $i: no TTS audio, using silence"
    fi

    OUT="./mixed/shot_${i}.mp4"
    if [ "$AUDIO_INPUT" = "anullsrc" ]; then
        ffmpeg -y -v error -i "$GEN" -f lavfi -i "anullsrc=r=48000:cl=stereo" \
            -filter_complex "[0:v]fps=${OUTPUT_FPS_VALUE},tpad=stop_mode=clone:stop_duration=2.0,trim=duration=${TARGET},setpts=PTS-STARTPTS[v];[1:a]atrim=start=0:end=${TARGET},asetpts=N/SR/TB[a]" \
            -map "[v]" -map "[a]" -t "$TARGET" \
            -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p \
            -c:a aac -ar 48000 -ac 2 -b:a 192k "$OUT"
    else
        ffmpeg -y -v error -i "$GEN" -i "$TTS" \
            -filter_complex "[0:v]fps=${OUTPUT_FPS_VALUE},tpad=stop_mode=clone:stop_duration=2.0,trim=duration=${TARGET},setpts=PTS-STARTPTS[v];[1:a]aresample=48000,aformat=channel_layouts=stereo,apad,atrim=start=0:end=${TARGET},asetpts=N/SR/TB[a]" \
            -map "[v]" -map "[a]" -t "$TARGET" \
            -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p \
            -c:a aac -ar 48000 -ac 2 -b:a 192k "$OUT"
    fi

    if [ ! -f "$OUT" ] || [ ! -s "$OUT" ]; then
        echo "Warning: Shot $i compose failed, skipping"
        continue
    fi
    echo "./mixed/shot_${i}.mp4" >> ./concat_inputs.txt
done

if [ ! -s ./concat_inputs.txt ]; then
    echo "Error: No valid shot videos found"
    exit 1
fi

MIX_COUNT=$(wc -l < ./concat_inputs.txt | tr -d ' ')
echo "Composing final video from $MIX_COUNT clips..."

FFMPEG_INPUTS=()
FILTER_PARTS=""
CONCAT_LABELS=""
IDX=0
while IFS= read -r CLIP; do
    [ -z "$CLIP" ] && continue
    FFMPEG_INPUTS+=(-i "$CLIP")
    FILTER_PARTS="${FILTER_PARTS}[${IDX}:v][${IDX}:a]"
    CONCAT_LABELS="${CONCAT_LABELS}[${IDX}:v][${IDX}:a]"
    IDX=$((IDX + 1))
done < ./concat_inputs.txt

# 用 concat filter 统一重编码，避免 concat demuxer + copy 的 AAC 时间戳漂移
ffmpeg -y -v error "${FFMPEG_INPUTS[@]}" \
    -filter_complex "${CONCAT_LABELS}concat=n=${IDX}:v=1:a=1[v][a]" \
    -map "[v]" -map "[a]" \
    -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p \
    -r "$OUTPUT_FPS_VALUE" -c:a aac -ar 48000 -ac 2 -b:a 192k \
    "./output_video.mp4"

if [ ! -f "./output_video.mp4" ] || [ ! -s "./output_video.mp4" ]; then
    echo "Error: Failed to compose video"
    exit 1
fi

echo "Uploading final video to R2..."
aws s3 cp "./output_video.mp4" \
    "s3://$R2_BUCKET_NAME/${TASK_ID}/output/video.mp4" \
    --endpoint-url "$R2_ENDPOINT_URL" \
    --content-type video/mp4

FINAL_URL="$R2_ENDPOINT_URL/${TASK_ID}/output/video.mp4"
echo "Final video URL: $FINAL_URL"

echo "Phase 6 completed successfully"

cat > /tmp/result.json <<EOF
{
    "taskId": "$TASK_ID",
    "videoPath": "${TASK_ID}/output/video.mp4",
    "videoUrl": "$FINAL_URL",
    "shotCount": $SHOT_COUNT
}
EOF
