import type { VisemeFrame } from './visemeAnalyzer'

/**
 * Browser-native 2.5D portrait talking-head rig using open-source MediaPipe
 * FaceLandmarker (`@mediapipe/tasks-vision`, Apache 2.0) and Bowyer-Watson
 * Delaunay triangle-mesh deformation on Canvas2D.
 *
 * Works zero-shot on any single 2D persona portrait photo at 60 FPS with zero
 * server GPU cost, and degrades gracefully when no frontal face is detected.
 */

export interface Point2D {
  x: number
  y: number
}

export type VertexRole =
  | 'border'
  | 'anchor'
  | 'jaw'
  | 'upperOuterLip'
  | 'lowerOuterLip'
  | 'upperInnerLip'
  | 'lowerInnerLip'
  | 'mouthCornerLeft'
  | 'mouthCornerRight'
  | 'leftUpperLid'
  | 'rightUpperLid'
  | 'leftLowerLid'
  | 'rightLowerLid'
  | 'leftBrow'
  | 'rightBrow'

export interface RigVertex {
  /** Normalized [0..1] source UV coordinates in the portrait image. */
  u: number
  v: number
  role: VertexRole
  /** 0..1 deformation influence weight for jaw/lip/lid/brow vertices. */
  weight: number
  /** Paired target point (e.g. lower eyelid point for an upper eyelid blink). */
  targetU?: number
  targetV?: number
}

export interface PortraitRig {
  vertices: RigVertex[]
  /** Triplets of vertex indices forming non-overlapping portrait triangles. */
  triangles: [number, number, number][]
  /** Ordered vertex indices for the upper inner lip seam (left corner -> right corner). */
  upperInnerLipIndices: number[]
  /** Ordered vertex indices for the lower inner lip seam (left corner -> right corner). */
  lowerInnerLipIndices: number[]
  /** Normalized face bounds and key centers for anatomical scaling. */
  faceCenter: Point2D
  faceWidth: number
  faceHeight: number
  mouthCenter: Point2D
  leftEyeCenter: Point2D
  rightEyeCenter: Point2D
}

export interface AvatarPose {
  viseme: VisemeFrame
  /** 0 (open) .. 1 (closed) blink closure. */
  blink: number
  /** Seconds elapsed for organic breathing, sway, and micro-motion. */
  timeSec: number
  /** Current conversational state modulates subtle posture and gaze. */
  callState: 'idle' | 'listening' | 'thinking' | 'speaking'
  /** Honors prefers-reduced-motion. */
  reducedMotion?: boolean
}

// Canonical MediaPipe 468/478 Face Mesh indices.
const JAW_INDICES = [152, 377, 400, 378, 379, 365, 397, 288, 148, 176, 149, 150, 136, 172, 58]
const UPPER_FACE_OVAL_INDICES = [10, 338, 297, 332, 284, 251, 389, 356, 454, 109, 67, 103, 54, 21, 162, 127, 234]
const NOSE_ANCHOR_INDICES = [168, 6, 197, 5, 1, 98, 327]

const LEFT_BROW_INDICES = [70, 63, 105, 66, 107]
const RIGHT_BROW_INDICES = [336, 296, 334, 293, 300]

const LEFT_EYE_CORNERS = [33, 133]
const LEFT_UPPER_LID = [161, 160, 159, 158, 157]
const LEFT_LOWER_LID = [163, 144, 145, 153, 154]

const RIGHT_EYE_CORNERS = [362, 263]
const RIGHT_UPPER_LID = [384, 385, 386, 387, 388]
const RIGHT_LOWER_LID = [381, 380, 374, 373, 390]

const MOUTH_LEFT_CORNER = 61
const MOUTH_RIGHT_CORNER = 291
const UPPER_OUTER_LIP = [185, 40, 39, 37, 0, 267, 269, 270, 409]
const LOWER_OUTER_LIP = [146, 91, 181, 84, 17, 314, 405, 321, 375]

const INNER_LEFT_CORNER = 78
const INNER_RIGHT_CORNER = 308
const UPPER_INNER_LIP = [191, 80, 81, 82, 13, 312, 311, 310, 415]
const LOWER_INNER_LIP = [95, 88, 178, 87, 14, 317, 402, 318, 324]

const MEDIAPIPE_WASM_ROOT = 'https://cdn.jsdelivr.net/npm/@mediapipe/tasks-vision@1.5.0/wasm'
const MEDIAPIPE_MODEL_URL =
  'https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task'

function clamp(v: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, v))
}

/**
 * Pure Bowyer-Watson Delaunay triangulation in 2D.
 * Produces clean, well-conditioned triangles for ~90 portrait rig vertices.
 */
export function triangulatePoints(points: Point2D[]): [number, number, number][] {
  const n = points.length
  if (n < 3) return []

  // Super-triangle comfortably enclosing [0, 1] x [0, 1].
  const all: Point2D[] = [
    ...points,
    { x: -10, y: -10 },
    { x: 20, y: -10 },
    { x: 0.5, y: 20 },
  ]
  const s0 = n
  const s1 = n + 1
  const s2 = n + 2

  type Tri = [number, number, number]
  let tris: Tri[] = [[s0, s1, s2]]

  const inCircumcircle = (t: Tri, p: Point2D): boolean => {
    const a = all[t[0]]
    const b = all[t[1]]
    const c = all[t[2]]
    const ax = a.x - p.x
    const ay = a.y - p.y
    const bx = b.x - p.x
    const by = b.y - p.y
    const cx = c.x - p.x
    const cy = c.y - p.y
    const det =
      (ax * ax + ay * ay) * (bx * cy - cx * by) -
      (bx * bx + by * by) * (ax * cy - cx * ay) +
      (cx * cx + cy * cy) * (ax * by - bx * ay)
    const orient = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    return orient > 0 ? det > 1e-10 : det < -1e-10
  }

  for (let i = 0; i < n; i++) {
    const p = all[i]
    const bad: Tri[] = []
    const kept: Tri[] = []
    for (const t of tris) {
      if (inCircumcircle(t, p)) bad.push(t)
      else kept.push(t)
    }

    const edgeCount = new Map<string, [number, number, number]>()
    const addEdge = (u: number, v: number) => {
      const a = u < v ? u : v
      const b = u < v ? v : u
      const key = `${a}:${b}`
      const existing = edgeCount.get(key)
      if (existing) existing[2]++
      else edgeCount.set(key, [u, v, 1])
    }
    for (const t of bad) {
      addEdge(t[0], t[1])
      addEdge(t[1], t[2])
      addEdge(t[2], t[0])
    }

    for (const [u, v, count] of edgeCount.values()) {
      if (count === 1) kept.push([u, v, i])
    }
    tris = kept
  }

  return tris.filter(([a, b, c]) => a < n && b < n && c < n)
}

/**
 * Builds a complete, artifact-free portrait deformation rig from MediaPipe's
 * 468/478 normalized facial landmarks.
 */
export function buildPortraitRigFromLandmarks(landmarks: ReadonlyArray<{ x: number; y: number }>): PortraitRig | null {
  if (landmarks.length < 468) return null

  const pt = (idx: number): Point2D => ({
    x: clamp(landmarks[idx].x, 0.01, 0.99),
    y: clamp(landmarks[idx].y, 0.01, 0.99),
  })

  const forehead = pt(10)
  const chin = pt(152)
  const leftCheek = pt(234)
  const rightCheek = pt(454)
  const faceHeight = Math.max(0.08, Math.hypot(chin.x - forehead.x, chin.y - forehead.y))
  const faceWidth = Math.max(0.06, Math.hypot(rightCheek.x - leftCheek.x, rightCheek.y - leftCheek.y))
  const faceCenter = {
    x: (leftCheek.x + rightCheek.x) * 0.5,
    y: (forehead.y + chin.y) * 0.5,
  }

  const mouthLeft = pt(MOUTH_LEFT_CORNER)
  const mouthRight = pt(MOUTH_RIGHT_CORNER)
  const mouthCenter = {
    x: (mouthLeft.x + mouthRight.x) * 0.5,
    y: (pt(13).y + pt(14).y) * 0.5,
  }

  const leftEyeCenter = {
    x: (pt(33).x + pt(133).x) * 0.5,
    y: (pt(159).y + pt(145).y) * 0.5,
  }
  const rightEyeCenter = {
    x: (pt(362).x + pt(263).x) * 0.5,
    y: (pt(386).y + pt(374).y) * 0.5,
  }

  const vertices: RigVertex[] = []
  const pushVertex = (v: RigVertex): number => {
    vertices.push(v)
    return vertices.length - 1
  }

  // 1. Anchored portrait perimeter (4x4 edge steps -> 16 edge vertices).
  const steps = 4
  for (let i = 0; i <= steps; i++) {
    const t = i / steps
    pushVertex({ u: t, v: 0, role: 'border', weight: 0 })
    pushVertex({ u: t, v: 1, role: 'border', weight: 0 })
  }
  for (let i = 1; i < steps; i++) {
    const t = i / steps
    pushVertex({ u: 0, v: t, role: 'border', weight: 0 })
    pushVertex({ u: 1, v: t, role: 'border', weight: 0 })
  }

  // 2. Soft buffer ring around the head/neck so background stays rock solid.
  for (let k = 0; k < 8; k++) {
    const angle = (k / 8) * Math.PI * 2
    const rx = faceWidth * 0.92
    const ry = faceHeight * 0.85
    const u = clamp(faceCenter.x + Math.cos(angle) * rx, 0.04, 0.96)
    const v = clamp(faceCenter.y + Math.sin(angle) * ry, 0.04, 0.96)
    pushVertex({ u, v, role: 'anchor', weight: 0 })
  }

  // 3. Rigid upper-face oval & nose anchors.
  for (const idx of UPPER_FACE_OVAL_INDICES) {
    const p = pt(idx)
    pushVertex({ u: p.x, v: p.y, role: 'anchor', weight: 0 })
  }
  for (const idx of NOSE_ANCHOR_INDICES) {
    const p = pt(idx)
    pushVertex({ u: p.x, v: p.y, role: 'anchor', weight: 0 })
  }

  // 4. Jawline weighted by closeness to the chin point.
  for (const idx of JAW_INDICES) {
    const p = pt(idx)
    const distFromChin = Math.hypot(p.x - chin.x, p.y - chin.y) / faceHeight
    const weight = clamp(1 - distFromChin * 1.15, 0.12, 1)
    pushVertex({ u: p.x, v: p.y, role: 'jaw', weight })
  }

  // 5. Eyebrows.
  for (const idx of LEFT_BROW_INDICES) {
    const p = pt(idx)
    pushVertex({ u: p.x, v: p.y, role: 'leftBrow', weight: 1 })
  }
  for (const idx of RIGHT_BROW_INDICES) {
    const p = pt(idx)
    pushVertex({ u: p.x, v: p.y, role: 'rightBrow', weight: 1 })
  }

  // 6. Eyes: corners anchored, upper lids paired to lower lids for natural blinks.
  for (const idx of [...LEFT_EYE_CORNERS, ...RIGHT_EYE_CORNERS]) {
    const p = pt(idx)
    pushVertex({ u: p.x, v: p.y, role: 'anchor', weight: 0 })
  }
  for (let i = 0; i < LEFT_UPPER_LID.length; i++) {
    const upper = pt(LEFT_UPPER_LID[i])
    const lower = pt(LEFT_LOWER_LID[i])
    pushVertex({ u: upper.x, v: upper.y, role: 'leftUpperLid', weight: 1, targetU: lower.x, targetV: lower.y })
    pushVertex({ u: lower.x, v: lower.y, role: 'leftLowerLid', weight: 1 })
  }
  for (let i = 0; i < RIGHT_UPPER_LID.length; i++) {
    const upper = pt(RIGHT_UPPER_LID[i])
    const lower = pt(RIGHT_LOWER_LID[i])
    pushVertex({ u: upper.x, v: upper.y, role: 'rightUpperLid', weight: 1, targetU: lower.x, targetV: lower.y })
    pushVertex({ u: lower.x, v: lower.y, role: 'rightLowerLid', weight: 1 })
  }

  // 7. Outer lip contour.
  pushVertex({ u: mouthLeft.x, v: mouthLeft.y, role: 'mouthCornerLeft', weight: 1 })
  pushVertex({ u: mouthRight.x, v: mouthRight.y, role: 'mouthCornerRight', weight: 1 })
  for (const idx of UPPER_OUTER_LIP) {
    const p = pt(idx)
    const centerBias = clamp(1 - Math.abs(p.x - mouthCenter.x) / (faceWidth * 0.28), 0.2, 1)
    pushVertex({ u: p.x, v: p.y, role: 'upperOuterLip', weight: centerBias })
  }
  for (const idx of LOWER_OUTER_LIP) {
    const p = pt(idx)
    const centerBias = clamp(1 - Math.abs(p.x - mouthCenter.x) / (faceWidth * 0.28), 0.2, 1)
    pushVertex({ u: p.x, v: p.y, role: 'lowerOuterLip', weight: centerBias })
  }

  // 8. Inner lip seam: separate upper/lower by a tiny epsilon on closed mouths
  // so triangulation never degenerates and opens cleanly along the real lip line.
  const innerLeft = pt(INNER_LEFT_CORNER)
  const innerRight = pt(INNER_RIGHT_CORNER)
  const innerLeftIdx = pushVertex({ u: innerLeft.x, v: innerLeft.y, role: 'mouthCornerLeft', weight: 0.9 })
  const innerRightIdx = pushVertex({ u: innerRight.x, v: innerRight.y, role: 'mouthCornerRight', weight: 0.9 })

  const seamEps = Math.max(0.0012, faceHeight * 0.004)
  const upperInnerLipIndices: number[] = [innerLeftIdx]
  const lowerInnerLipIndices: number[] = [innerLeftIdx]

  for (let i = 0; i < UPPER_INNER_LIP.length; i++) {
    const up = pt(UPPER_INNER_LIP[i])
    const lo = pt(LOWER_INNER_LIP[i])
    const midY = (up.y + lo.y) * 0.5
    const upY = Math.min(up.y, midY - seamEps)
    const loY = Math.max(lo.y, midY + seamEps)
    const centerBias = clamp(1 - Math.abs(up.x - mouthCenter.x) / (faceWidth * 0.24), 0.25, 1)
    upperInnerLipIndices.push(pushVertex({ u: up.x, v: upY, role: 'upperInnerLip', weight: centerBias }))
    lowerInnerLipIndices.push(pushVertex({ u: lo.x, v: loY, role: 'lowerInnerLip', weight: centerBias }))
  }
  upperInnerLipIndices.push(innerRightIdx)
  lowerInnerLipIndices.push(innerRightIdx)

  const rawTriangles = triangulatePoints(vertices.map(v => ({ x: v.u, y: v.v })))

  // Exclude triangles strictly spanning the inner lip opening so the shaded
  // oral cavity renders naturally behind the parting lips.
  const innerSet = new Set<number>([...upperInnerLipIndices, ...lowerInnerLipIndices])
  const triangles = rawTriangles.filter(([a, b, c]) => !(innerSet.has(a) && innerSet.has(b) && innerSet.has(c)))

  return {
    vertices,
    triangles,
    upperInnerLipIndices,
    lowerInnerLipIndices,
    faceCenter,
    faceWidth,
    faceHeight,
    mouthCenter,
    leftEyeCenter,
    rightEyeCenter,
  }
}

/** Computes deformed normalized [0..1] vertex positions for the current animation frame. */
export function deformPortraitVertices(rig: PortraitRig, pose: AvatarPose): Point2D[] {
  const { viseme, blink, timeSec, callState, reducedMotion } = pose
  const motionScale = reducedMotion ? 0.35 : 1

  const jawDrop = rig.faceHeight * 0.062 * viseme.jawOpen * (1 - viseme.lipTension * 0.35)
  const upperLift = rig.faceHeight * 0.011 * viseme.jawOpen
  const cornerSpread = rig.faceWidth * 0.032 * viseme.mouthWidth
  const smileLift =
    rig.faceHeight *
    (callState === 'listening' ? 0.008 : 0.004 + 0.008 * Math.max(0, viseme.mouthWidth)) *
    motionScale
  const browLift =
    rig.faceHeight *
    (0.015 * viseme.emphasis + (callState === 'listening' ? 0.005 : 0) + 0.003 * Math.sin(timeSec * 0.9)) *
    motionScale
  const blinkAmt = clamp(blink, 0, 1)

  return rig.vertices.map(v => {
    let x = v.u
    let y = v.v

    switch (v.role) {
      case 'jaw':
        y += jawDrop * 0.72 * v.weight
        break
      case 'lowerOuterLip':
        y += jawDrop * (0.85 * v.weight + 0.15)
        x += (v.u - rig.mouthCenter.x) * (viseme.mouthWidth * 0.08)
        break
      case 'lowerInnerLip':
        y += jawDrop * (0.98 * v.weight + 0.12)
        x += (v.u - rig.mouthCenter.x) * (viseme.mouthWidth * 0.07)
        break
      case 'upperOuterLip':
        y -= upperLift * v.weight
        x += (v.u - rig.mouthCenter.x) * (viseme.mouthWidth * 0.06)
        break
      case 'upperInnerLip':
        y -= upperLift * 1.15 * v.weight
        x += (v.u - rig.mouthCenter.x) * (viseme.mouthWidth * 0.05)
        break
      case 'mouthCornerLeft':
        x -= cornerSpread * v.weight
        y += jawDrop * 0.18 - smileLift * v.weight
        break
      case 'mouthCornerRight':
        x += cornerSpread * v.weight
        y += jawDrop * 0.18 - smileLift * v.weight
        break
      case 'leftUpperLid':
      case 'rightUpperLid':
        if (v.targetU !== undefined && v.targetV !== undefined) {
          x += (v.targetU - v.u) * blinkAmt * 0.25
          y += (v.targetV - v.v) * blinkAmt * 0.94
        }
        break
      case 'leftLowerLid':
      case 'rightLowerLid':
        y -= rig.faceHeight * 0.004 * blinkAmt
        break
      case 'leftBrow':
      case 'rightBrow':
        y -= browLift * v.weight
        break
      default:
        break
    }

    return { x: clamp(x, 0, 1), y: clamp(y, 0, 1) }
  })
}

/** Smooth blink controller with natural randomized intervals and occasional double-blinks. */
export class BlinkController {
  private nextBlinkAt = 2.4
  private blinkStart = -1
  private pendingDouble = false

  update(timeSec: number): number {
    const duration = 0.145
    if (this.blinkStart >= 0) {
      const elapsed = timeSec - this.blinkStart
      if (elapsed < duration) {
        // Fast close, smooth open.
        const phase = elapsed / duration
        return phase < 0.42 ? Math.sin((phase / 0.42) * (Math.PI / 2)) : Math.cos(((phase - 0.42) / 0.58) * (Math.PI / 2))
      }
      this.blinkStart = -1
      if (this.pendingDouble) {
        this.pendingDouble = false
        this.nextBlinkAt = timeSec + 0.16
      } else {
        // Deterministic-friendly pseudo-random next interval in [2.6, 5.4]s.
        const frac = Math.abs(Math.sin(timeSec * 12.9898) * 43758.5453) % 1
        this.nextBlinkAt = timeSec + 2.6 + frac * 2.8
        this.pendingDouble = frac > 0.82
      }
      return 0
    }
    if (timeSec >= this.nextBlinkAt) {
      this.blinkStart = timeSec
      return 0.05
    }
    return 0
  }
}

/** Draws one affine-textured triangle on Canvas2D with slight overlap to prevent subpixel seams. */
function drawTexturedTriangle(
  ctx: CanvasRenderingContext2D,
  img: CanvasImageSource,
  sx0: number, sy0: number,
  sx1: number, sy1: number,
  sx2: number, sy2: number,
  dx0: number, dy0: number,
  dx1: number, dy1: number,
  dx2: number, dy2: number,
): void {
  const denom = sx0 * (sy1 - sy2) + sx1 * (sy2 - sy0) + sx2 * (sy0 - sy1)
  if (Math.abs(denom) < 1e-4) return

  // Expand clip triangle slightly from its centroid to eliminate hairline seams.
  const cx = (dx0 + dx1 + dx2) / 3
  const cy = (dy0 + dy1 + dy2) / 3
  const pad = (x: number, y: number): [number, number] => {
    const vx = x - cx
    const vy = y - cy
    const len = Math.hypot(vx, vy)
    if (len < 1e-4) return [x, y]
    return [x + (vx / len) * 0.45, y + (vy / len) * 0.45]
  }
  const [p0x, p0y] = pad(dx0, dy0)
  const [p1x, p1y] = pad(dx1, dy1)
  const [p2x, p2y] = pad(dx2, dy2)

  const m11 = (dx0 * (sy1 - sy2) + dx1 * (sy2 - sy0) + dx2 * (sy0 - sy1)) / denom
  const m12 = (dx0 * (sx2 - sx1) + dx1 * (sx0 - sx2) + dx2 * (sx1 - sx0)) / denom
  const m13 = (dx0 * (sx1 * sy2 - sx2 * sy1) + dx1 * (sx2 * sy0 - sx0 * sy2) + dx2 * (sx0 * sy1 - sx1 * sy0)) / denom

  const m21 = (dy0 * (sy1 - sy2) + dy1 * (sy2 - sy0) + dy2 * (sy0 - sy1)) / denom
  const m22 = (dy0 * (sx2 - sx1) + dy1 * (sx0 - sx2) + dy2 * (sx1 - sx0)) / denom
  const m23 = (dy0 * (sx1 * sy2 - sx2 * sy1) + dy1 * (sx2 * sy0 - sx0 * sy2) + dy2 * (sx0 * sy1 - sx1 * sy0)) / denom

  ctx.save()
  ctx.beginPath()
  ctx.moveTo(p0x, p0y)
  ctx.lineTo(p1x, p1y)
  ctx.lineTo(p2x, p2y)
  ctx.closePath()
  ctx.clip()
  ctx.transform(m11, m21, m12, m22, m13, m23)
  ctx.drawImage(img, 0, 0)
  ctx.restore()
}

/**
 * Renders one 60 FPS frame of the talking-head portrait onto a Canvas2D context.
 * Uses cover-fit framing plus subtle 2.5D breathing, head sway, oral cavity
 * shading, and affine triangle mesh deformation.
 */
export function renderTalkingHeadFrame(
  ctx: CanvasRenderingContext2D,
  img: HTMLImageElement,
  rig: PortraitRig | null,
  pose: AvatarPose,
  canvasWidth: number,
  canvasHeight: number,
): void {
  const imgW = img.naturalWidth || img.width
  const imgH = img.naturalHeight || img.height
  if (!imgW || !imgH || !canvasWidth || !canvasHeight) return

  // Cover-fit portrait slightly zoomed in (1.05x) so subtle head sway never shows borders.
  const baseScale = Math.max(canvasWidth / imgW, canvasHeight / imgH) * 1.05
  const drawW = imgW * baseScale
  const drawH = imgH * baseScale
  // Bias vertical framing slightly upward toward the face/eyes if known.
  const focusY = rig ? clamp(rig.faceCenter.y, 0.28, 0.52) : 0.38
  const offsetX = (canvasWidth - drawW) * 0.5
  const offsetY = clamp(canvasHeight * 0.44 - drawH * focusY, canvasHeight - drawH, 0)

  const motion = pose.reducedMotion ? 0 : 1
  const t = pose.timeSec
  const breath = Math.sin(t * 1.45) * 0.0045 * motion
  const swayX = (Math.sin(t * 0.65) * 2.8 + (pose.callState === 'thinking' ? Math.sin(t * 1.1) * 2.2 : 0)) * motion
  const swayY =
    (Math.sin(t * 1.45) * 2.0 + pose.viseme.emphasis * 3.2 * Math.sin(t * 5.2)) * motion
  const tiltRad =
    (Math.sin(t * 0.52) * 0.011 +
      (pose.callState === 'listening' ? 0.014 : 0) +
      pose.viseme.emphasis * 0.012 * Math.cos(t * 3.6)) *
    motion

  ctx.clearRect(0, 0, canvasWidth, canvasHeight)
  ctx.save()
  // Pivot around lower-center neck for organic head movement.
  const pivotX = canvasWidth * 0.5
  const pivotY = canvasHeight * 0.85
  ctx.translate(pivotX + swayX, pivotY + swayY)
  ctx.rotate(tiltRad)
  ctx.scale(1 + breath, 1 + breath)
  ctx.translate(-pivotX, -pivotY)

  if (!rig) {
    ctx.drawImage(img, offsetX, offsetY, drawW, drawH)
    ctx.restore()
    return
  }

  const deformed = deformPortraitVertices(rig, pose)

  // 1. Paint anatomically shaded oral cavity strictly behind the parting inner lips.
  if (pose.viseme.jawOpen > 0.03) {
    ctx.save()
    ctx.beginPath()
    rig.upperInnerLipIndices.forEach((idx, i) => {
      const p = deformed[idx]
      const x = offsetX + p.x * drawW
      const y = offsetY + p.y * drawH
      if (i === 0) ctx.moveTo(x, y)
      else ctx.lineTo(x, y)
    })
    for (let i = rig.lowerInnerLipIndices.length - 1; i >= 0; i--) {
      const p = deformed[rig.lowerInnerLipIndices[i]]
      ctx.lineTo(offsetX + p.x * drawW, offsetY + p.y * drawH)
    }
    ctx.closePath()

    const mcX = offsetX + rig.mouthCenter.x * drawW
    const mcY = offsetY + rig.mouthCenter.y * drawH
    const cavityR = Math.max(8, rig.faceWidth * drawW * 0.24)
    const grad = ctx.createRadialGradient(mcX, mcY, cavityR * 0.1, mcX, mcY, cavityR)
    grad.addColorStop(0, '#120607')
    grad.addColorStop(0.65, '#2b1111')
    grad.addColorStop(1, '#3d1918')
    ctx.fillStyle = grad
    ctx.fill()

    // Soft upper-teeth highlight band on open vowel shapes.
    if (pose.viseme.jawOpen > 0.2 && pose.viseme.mouthWidth > -0.35) {
      ctx.clip()
      const topMid = deformed[rig.upperInnerLipIndices[Math.floor(rig.upperInnerLipIndices.length / 2)]]
      const toothW = rig.faceWidth * drawW * 0.22
      const toothH = Math.max(2.5, rig.faceHeight * drawH * 0.022 * Math.min(1, pose.viseme.jawOpen * 1.4))
      const toothX = offsetX + topMid.x * drawW
      const toothY = offsetY + topMid.y * drawH + toothH * 0.35
      const toothGrad = ctx.createLinearGradient(toothX, toothY - toothH, toothX, toothY + toothH)
      toothGrad.addColorStop(0, 'rgba(235, 224, 212, 0.52)')
      toothGrad.addColorStop(1, 'rgba(215, 200, 188, 0.12)')
      ctx.fillStyle = toothGrad
      ctx.beginPath()
      ctx.ellipse(toothX, toothY, toothW * 0.5, toothH, 0, 0, Math.PI * 2)
      ctx.fill()
    }
    ctx.restore()
  }

  // 2. Render deformed portrait triangle mesh.
  for (const [i0, i1, i2] of rig.triangles) {
    const v0 = rig.vertices[i0]
    const v1 = rig.vertices[i1]
    const v2 = rig.vertices[i2]
    const d0 = deformed[i0]
    const d1 = deformed[i1]
    const d2 = deformed[i2]
    drawTexturedTriangle(
      ctx,
      img,
      v0.u * imgW, v0.v * imgH,
      v1.u * imgW, v1.v * imgH,
      v2.u * imgW, v2.v * imgH,
      offsetX + d0.x * drawW, offsetY + d0.y * drawH,
      offsetX + d1.x * drawW, offsetY + d1.y * drawH,
      offsetX + d2.x * drawW, offsetY + d2.y * drawH,
    )
  }

  ctx.restore()
}

// Singleton lazy-loaded MediaPipe FaceLandmarker instance so switching personas
// or re-entering calls never re-downloads WASM/model weights.
type MediaPipeLandmarker = {
  detect: (image: HTMLImageElement) => { faceLandmarks?: Array<Array<{ x: number; y: number }>> }
}
let landmarkerPromise: Promise<MediaPipeLandmarker | null> | null = null

async function getFaceLandmarker(): Promise<MediaPipeLandmarker | null> {
  if (typeof window === 'undefined') return null
  if (!landmarkerPromise) {
    landmarkerPromise = (async () => {
      try {
        const vision = await import('@mediapipe/tasks-vision')
        const fileset = await vision.FilesetResolver.forVisionTasks(MEDIAPIPE_WASM_ROOT)
        try {
          return await vision.FaceLandmarker.createFromOptions(fileset, {
            baseOptions: { modelAssetPath: MEDIAPIPE_MODEL_URL, delegate: 'GPU' },
            runningMode: 'IMAGE',
            numFaces: 1,
          })
        } catch {
          return await vision.FaceLandmarker.createFromOptions(fileset, {
            baseOptions: { modelAssetPath: MEDIAPIPE_MODEL_URL, delegate: 'CPU' },
            runningMode: 'IMAGE',
            numFaces: 1,
          })
        }
      } catch {
        return null
      }
    })()
  }
  return landmarkerPromise
}

/** Runs MediaPipe FaceLandmarker on a loaded portrait image and returns its animation rig. */
export async function detectPortraitRig(img: HTMLImageElement): Promise<PortraitRig | null> {
  try {
    const landmarker = await getFaceLandmarker()
    if (!landmarker) return null
    const result = landmarker.detect(img)
    const landmarks = result.faceLandmarks?.[0]
    if (!landmarks || landmarks.length < 468) return null
    return buildPortraitRigFromLandmarks(landmarks)
  } catch {
    return null
  }
}
