import { spawn } from 'child_process'
import { mkdtemp, writeFile, readFile, rm } from 'fs/promises'
import { accessSync, constants } from 'fs'
import { tmpdir } from 'os'
import { join } from 'path'
import ffmpegStatic from 'ffmpeg-static'

// Release artifacts may omit the postinstall-downloaded binary. Preserve an
// explicit operator override, otherwise use the bundled executable when present
// and fall back to the system executable on PATH.
export function selectFfmpegPath(configured: string | undefined, bundled: string | null): string {
  if (configured) return configured
  if (bundled) {
    try { accessSync(bundled, constants.X_OK); return bundled } catch { /* use system ffmpeg */ }
  }
  return 'ffmpeg'
}
const ffmpegPath = selectFfmpegPath(process.env.FFMPEG_PATH, ffmpegStatic)

// Extract a compact audio track from a video container before sending it to
// Whisper. Video files are far larger than their audio, and the transcription
// endpoint caps upload size — so we strip the video stream and downsample to
// mono 16 kHz AAC, which is what Whisper wants and a fraction of the size.
//
// ffmpeg-static ships a platform binary (no system install required). We round-
// trip through temp files because MP4/M4A output needs a seekable sink for its
// moov atom; the temp dir is always removed, even on failure.
export async function extractAudio(videoBuffer: Buffer): Promise<Buffer> {
  const dir = await mkdtemp(join(tmpdir(), 'llog-audio-'))
  const inPath = join(dir, 'in')
  const outPath = join(dir, 'out.m4a')
  try {
    await writeFile(inPath, videoBuffer)
    await runFfmpeg([
      '-i', inPath,
      '-vn',            // drop the video stream
      '-ac', '1',       // mono
      '-ar', '16000',   // 16 kHz (Whisper's working rate)
      '-c:a', 'aac',
      '-b:a', '64k',
      '-y', outPath,
    ])
    return await readFile(outPath)
  } finally {
    await rm(dir, { recursive: true, force: true }).catch(() => {})
  }
}

function runFfmpeg(args: string[]): Promise<void> {
  return new Promise((resolve, reject) => {
    const proc = spawn(ffmpegPath as string, args, { stdio: ['ignore', 'ignore', 'pipe'] })
    let stderr = ''
    proc.stderr.on('data', d => { stderr += d.toString() })
    proc.on('error', reject)
    proc.on('close', code => {
      if (code === 0) resolve()
      else reject(new Error(`ffmpeg exited ${code}: ${stderr.slice(-500)}`))
    })
  })
}
