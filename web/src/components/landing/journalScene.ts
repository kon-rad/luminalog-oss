import * as T from 'three'
import { RoundedBoxGeometry } from 'three/examples/jsm/geometries/RoundedBoxGeometry.js'

export function createScene(canvas: HTMLCanvasElement, onReply: (reply: boolean) => void) {
  const renderer = new T.WebGLRenderer({ canvas, alpha: true, antialias: true })
  const scene = new T.Scene()
  const camera = new T.OrthographicCamera(-4.64, 4.64, 4, -4, .1, 40)
  camera.position.z = 14
  const key = new T.DirectionalLight(0xffe1bf, 3)
  key.position.set(4, 5, 4)
  const rim = new T.DirectionalLight(0xff9859, 5)
  rim.position.set(-3, 4, -3)
  scene.add(key, rim, new T.HemisphereLight(0xffeeee, 0x9686b1, 1.5))
  const sphere = new T.SphereGeometry(1, 32, 24)
  const clay = (color: number) => new T.MeshStandardMaterial({ color, roughness: .64 })
  const skin = clay(0xb96542), hair = clay(0x281c29), coat = clay(0x237272)
  const gold = clay(0xf9ae50), ink = clay(0x291729)
  const glow = new T.MeshBasicMaterial({ color: 0xffcb83 })
  const blue = new T.MeshBasicMaterial({ color: 0x91efe1 })
  function ball(parent: T.Object3D, material: T.Material, x: number, y: number, z: number, w: number, h = w, d = w) {
    const mesh = new T.Mesh(sphere, material)
    mesh.scale.set(w, h, d)
    mesh.position.set(x, y, z)
    parent.add(mesh)
    return mesh
  }

  // Three-quarter profile, with the jaw, hair and ear moving together.
  const head = new T.Group()
  scene.add(head)
  head.position.set(-1.55, -.93, 0)
  head.rotation.y = .93
  ball(scene, coat, -1.75, -4.06, 0, 2, 1.46, 1.1)
  ball(scene, skin, -1.69, -2.22, 0, .49, .95, .46)
  ball(scene, coat, -1.7, -2.78, 0, .83, .44, .75)
  ball(head, skin, 0, 0, 0, 1.04, 1.29, 1.07)
  ball(head, skin, 0, -.48, .36, .85, .81, .82)
  ball(head, skin, 0, -.17, 1.12, .17, .18, .22)
  const mouth = ball(head, ink, 0, -.54, 1.17, .17, .04, .035)
  for (const side of [-1, 1]) {
    ball(head, ink, side * .43, .03, .976, .072, .106, .058)
    ball(head, hair, side * .43, .27, .947, .2, .045, .065).rotation.z = side * -.14
  }
  ball(head, hair, 0, .36, -.33, 1.23, 1.36, 1.07)
  ball(head, hair, 0, 1.35, -1.06, .81, .8, .81)
  for (let i = 0; i < 12; i++) {
    const a = i * Math.PI / 6
    ball(head, hair, Math.cos(a) * .89, .85 + Math.sin(a) * .18, Math.sin(a) * .79 - .12, .46)
  }
  ball(head, skin, -.99, -.24, .15, .24, .33, .22)
  ball(head, gold, -1.08, -.52, .24, .115)

  const phone = new T.Group()
  scene.add(phone)
  phone.position.set(1.3, -1.83, .9)
  phone.rotation.set(.08, -.92, -.31)
  const body = new T.Mesh(new RoundedBoxGeometry(.91, 1.79, .15, 4, .075), clay(0x283240))
  phone.add(body)
  const screen = new T.Mesh(new RoundedBoxGeometry(.82, 1.65, .03, 3, .015), blue)
  screen.position.z = .08
  phone.add(screen)
  const light = new T.PointLight(0x91efe1, 2.2, 4)
  light.position.set(.7, -1.7, 1.6)
  scene.add(light)
  ball(scene, coat, 1.72, -3.82, .65, .63, 1.2, .62).rotation.z = .35
  ball(phone, skin, .23, -.77, -.13, .43, .59, .24)
  for (let i = 0; i < 4; i++) {
    ball(phone, skin, .38, -.18 - .19 * i, .135, .24 - i * .022, .096, .1)
  }
  ball(phone, skin, -.18, -.89, .07, .34, .27, .22)
  ball(phone, skin, -.3, -.63, .17, .13, .4, .11).rotation.z = .36

  // A tilted, rotating constellation. Each new link draws from its first endpoint.
  const map = new T.Group()
  map.position.set(.58, 2.05, 0)
  scene.add(map)
  const points = Array.from({ length: 32 }, (_, i) => {
    const a = i * 2.4, r = Math.sqrt(i / 32)
    return new T.Vector3(3.22 * r * Math.cos(a), 1.53 * r * Math.sin(a), 1.65 * Math.sin(i * 4.1))
  })
  const links = new T.BufferGeometry()
  const vertices = new T.BufferAttribute(new Float32Array(6 * (points.length - 1)), 3)
  links.setAttribute('position', vertices)
  const lines = new T.LineSegments(links, new T.LineBasicMaterial({ color: 0xffcf94, transparent: true, opacity: .56 }))
  lines.frustumCulled = false
  map.add(lines)
  const nodes = points.map((point, i) => {
    const size = i % 5 ? .056 : .136
    const dot = ball(map, i % 5 ? glow : blue, point.x, point.y, point.z, size)
    if (!(i % 5)) ball(map, new T.MeshBasicMaterial({ color: 0x91efe1, transparent: true, opacity: .14 }), point.x, point.y, point.z, .25)
    return dot
  })
  const parents = points.slice(1).map((point, i) => points.slice(0, i + 1)
    .reduce((best, p) => point.distanceTo(p) < point.distanceTo(best) ? p : best))
  const wave = Array.from({ length: 11 }, () => ball(scene, glow, 0, 0, 1.4, .032))
  const pulse = ball(scene, blue, 0, 0, 1, .1)
  const end = new T.Vector3()
  let elapsed = 0, last = 0, frame = 0, active = false, visible = false, replying = false
  function draw() {
    const t = elapsed % 10
    const reply = t >= 5
    if (reply !== replying) {
      replying = reply
      onReply(reply)
    }
    head.rotation.z = -.09 + .045 * Math.sin(elapsed * 3)
    mouth.scale.y = reply ? .024 : .04 + .069 * Math.abs(Math.sin(t * 12))
    map.rotation.y = elapsed * .22
    map.rotation.x = .16 * Math.sin(elapsed)
    parents.forEach((start, i) => {
      const progress = T.MathUtils.clamp((t - 1.3) * 1.4 - i * .11, 0, 1)
      end.lerpVectors(start, points[i + 1], progress)
      vertices.setXYZ(i * 2, start.x, start.y, start.z)
      vertices.setXYZ(i * 2 + 1, end.x, end.y, end.z)
      nodes[i + 1].scale.setScalar((i % 5 === 4 ? .136 : .056) * (.68 + .32 * progress))
    })
    vertices.needsUpdate = true
    wave.forEach((bar, i) => {
      bar.material = reply ? blue : glow
      bar.position.x = .02 + .086 * i
      bar.position.y = -1.43
      bar.scale.y = .05 + .2 * Math.sin(i * .314) * Math.abs(Math.sin(elapsed * 9 + (reply ? i : -i) * .55))
    })
    const phase = (t % 2.5) / 2.5
    const u = reply ? 1 - phase : phase
    pulse.position.set(1.6 - u, -.83 + u * 2.88, 1)
    pulse.material = reply ? blue : glow
    pulse.scale.setScalar(.12 * Math.sin(Math.PI * phase))
    renderer.render(scene, camera)
  }
  function tick(now: number) {
    if (now - last >= 32) {
      elapsed += Math.min(now - last, 80) / 1000
      last = now
      draw()
    }
    frame = requestAnimationFrame(tick)
  }
  function update() {
    cancelAnimationFrame(frame)
    if (active && visible) frame = requestAnimationFrame(tick)
  }
  const visibility = new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; update() })
  visibility.observe(canvas)
  const resize = new ResizeObserver(() => {
    renderer.setPixelRatio(Math.min(devicePixelRatio, 1.75))
    renderer.setSize(canvas.clientWidth, canvas.clientHeight, false)
    draw()
  })
  resize.observe(canvas)
  elapsed = 4.95
  draw()
  let first = true
  return {
    play(value: boolean) {
      if (first && value) elapsed = 0
      first = false
      active = value
      update()
    },
    dispose() {
      cancelAnimationFrame(frame)
      visibility.disconnect()
      resize.disconnect()
      scene.traverse(obj => {
        if (obj instanceof T.Mesh || obj instanceof T.LineSegments) {
          obj.geometry.dispose()
          obj.material.dispose()
        }
      })
      renderer.dispose()
    },
  }
}
