import SceneKit
import SwiftUI

/// Eva's mascot: a small 3D head that blinks, looks around and changes with what Eva is
/// doing. Every mood has a small motion of its own, kept slow and light to draw.
public struct EvaMascot: View {
    public enum Mood: Equatable {
        case idle, listening, thinking, acting, done, failed
    }

    public var mood: Mood
    /// Where the head looks, each axis from -1 to 1. Positive height looks down.
    public var gaze: CGSize
    /// At rest, skip the constant hover and only blink or glance now and then. A mascot that
    /// is always on screen should not keep the graphics chip drawing while nothing happens.
    public var calm: Bool

    public init(mood: Mood = .idle, gaze: CGSize = .zero, calm: Bool = false) {
        self.mood = mood
        self.gaze = gaze
        self.calm = calm
    }

    public var body: some View {
        HeadView(mood: mood, gaze: gaze, calm: calm)
            .aspectRatio(1, contentMode: .fit)
            .accessibilityLabel("Eva")
    }
}

private struct HeadView: NSViewRepresentable {
    let mood: EvaMascot.Mood
    let gaze: CGSize
    let calm: Bool

    func makeCoordinator() -> EvaHead { EvaHead() }

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = context.coordinator.scene
        view.pointOfView = context.coordinator.camera
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 30
        view.rendersContinuously = false
        context.coordinator.calm = calm
        context.coordinator.apply(mood: mood, gaze: gaze, animated: false)
        context.coordinator.startBlinking()
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        context.coordinator.calm = calm
        context.coordinator.apply(mood: mood, gaze: gaze, animated: true)
    }

    static func dismantleNSView(_ view: SCNView, coordinator: EvaHead) {
        coordinator.stop()
    }
}

/// The head's scene: the shell, the two eyes and the poses for each mood.
@MainActor final class EvaHead {
    let scene = SCNScene()
    let camera = SCNNode()
    /// Turns toward the gaze and holds the mood's pose.
    private let pose = SCNNode()
    /// Carries the looping motion of each mood.
    private let motion = SCNNode()
    private var eyes: [SCNNode] = []
    private let eyeMaterial = SCNMaterial()
    private var mood: EvaMascot.Mood?
    /// See `EvaMascot.calm`.
    var calm = false {
        didSet { if calm != oldValue { mood = nil } }
    }
    private var eyeHeight: CGFloat = 1
    private var blinkTask: Task<Void, Never>?

    init() {
        let shell = SCNNode(geometry: Self.shell)
        motion.addChildNode(shell)

        eyeMaterial.lightingModel = .constant
        for box in Self.eyeBoxes {
            let size = box.size
            let eye = SCNNode(geometry: SCNBox(width: size.x, height: size.y, length: size.z, chamferRadius: 0))
            eye.geometry?.firstMaterial = eyeMaterial
            eye.position = box.center
            motion.addChildNode(eye)
            eyes.append(eye)
        }
        pose.addChildNode(motion)
        scene.rootNode.addChildNode(pose)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 520
        scene.rootNode.addChildNode(ambient)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 780
        key.eulerAngles = SCNVector3(-0.7, -0.45, 0)
        scene.rootNode.addChildNode(key)

        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 24
        camera.camera?.zNear = 1
        camera.camera?.zFar = 200
        camera.position = SCNVector3(0, 0, 58)
        scene.rootNode.addChildNode(camera)
    }

    func apply(mood: EvaMascot.Mood, gaze: CGSize, animated: Bool) {
        let look = Self.look(for: mood)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.25 : 0
        pose.eulerAngles = SCNVector3(
            look.pitch + max(-1, min(1, gaze.height)) * 0.28,
            max(-1, min(1, gaze.width)) * 0.45,
            0
        )
        eyeMaterial.diffuse.contents = look.eyes
        eyeHeight = look.eyeHeight
        for eye in eyes { eye.scale = SCNVector3(1, eyeHeight, 1) }
        SCNTransaction.commit()

        guard mood != self.mood else { return }
        self.mood = mood
        motion.removeAllAnimations()
        if let loop = look.loop, !(calm && mood == .idle) {
            let animation = CABasicAnimation(keyPath: loop.keyPath)
            animation.fromValue = -loop.amount
            animation.toValue = loop.amount
            animation.duration = loop.period
            animation.autoreverses = true
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            motion.addAnimation(animation, forKey: "loop")
        }
        guard animated else { return }
        switch mood {
        case .done: play("position.y", [0, 1.0, 0, 0.35, 0], over: 0.6, on: pose)
        case .failed: play("eulerAngles.y", [0, -0.2, 0.2, -0.1, 0.1, 0], over: 0.6, on: pose, additive: true)
        case .listening: play("position.y", [0, 0.5, 0], over: 0.3, on: pose)
        default: break
        }
    }

    /// Runs a short one-off movement on top of whatever the node is already doing.
    private func play(_ keyPath: String, _ values: [CGFloat], over duration: Double, on node: SCNNode, additive: Bool = false) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.duration = duration
        animation.isAdditive = additive
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        node.addAnimation(animation, forKey: "once." + keyPath)
    }

    /// Every few seconds the head blinks, and while idle it sometimes glances aside or
    /// tilts, so it never sits perfectly still.
    func startBlinking() {
        blinkTask?.cancel()
        blinkTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Double.random(in: 2.5...6)))
                guard let self, !Task.isCancelled else { return }
                self.blink()
                guard self.mood == .idle else { continue }
                let side: CGFloat = Bool.random() ? 1 : -1
                switch Int.random(in: 0..<5) {
                case 0: self.play("eulerAngles.y", [0, 0.22 * side, 0.22 * side, 0], over: 1.5, on: self.pose, additive: true)
                case 1: self.play("eulerAngles.z", [0, 0.07 * side, 0], over: 1.6, on: self.pose)
                default: break
                }
            }
        }
    }

    func stop() {
        blinkTask?.cancel()
        motion.removeAllAnimations()
        pose.removeAllAnimations()
    }

    private func blink() {
        for eye in eyes {
            let animation = CAKeyframeAnimation(keyPath: "scale.y")
            animation.values = [eyeHeight, 0.08, eyeHeight]
            animation.keyTimes = [0, 0.45, 1]
            animation.duration = 0.18
            eye.addAnimation(animation, forKey: "blink")
        }
    }

    private struct Look {
        var eyes: NSColor
        var eyeHeight: CGFloat
        var pitch: CGFloat
        var loop: (keyPath: String, amount: CGFloat, period: Double)?
    }

    private static func look(for mood: EvaMascot.Mood) -> Look {
        let blue = NSColor(srgbRed: 0.0, green: 0.84, blue: 0.99, alpha: 1)
        switch mood {
        case .idle:
            return Look(eyes: blue, eyeHeight: 1, pitch: 0, loop: ("position.y", 0.22, 2.2))
        case .listening:
            return Look(eyes: NSColor(srgbRed: 0.55, green: 0.95, blue: 1, alpha: 1), eyeHeight: 1.3, pitch: -0.1,
                        loop: ("position.y", 0.35, 0.9))
        case .thinking:
            return Look(eyes: blue, eyeHeight: 0.5, pitch: -0.05, loop: ("eulerAngles.y", 0.3, 1.5))
        case .acting:
            return Look(eyes: blue, eyeHeight: 0.8, pitch: 0.06, loop: ("eulerAngles.x", 0.07, 0.3))
        case .done:
            return Look(eyes: NSColor(srgbRed: 0.35, green: 0.95, blue: 0.55, alpha: 1), eyeHeight: 0.45, pitch: -0.08,
                        loop: ("position.y", 0.18, 1.6))
        case .failed:
            return Look(eyes: NSColor(srgbRed: 1, green: 0.36, blue: 0.3, alpha: 1), eyeHeight: 0.35, pitch: 0.2,
                        loop: ("eulerAngles.z", 0.035, 2.0))
        }
    }

    // MARK: Geometry, built once from the voxel grid

    private static let grid: [[[Character]]] = MascotVoxels.layers.reversed().map { layer in
        layer.split(separator: "/").map(Array.init)
    }

    /// The character at a cell, or `.` outside the grid. `z` counts layers from the bottom.
    private static func cell(_ x: Int, _ y: Int, _ z: Int) -> Character {
        guard z >= 0, z < grid.count, y >= 0, y < grid[z].count, x >= 0, x < grid[z][y].count else { return "." }
        return grid[z][y][x]
    }

    /// A grid corner in scene space: centred, y up, front of the head toward the camera.
    private static func point(_ x: Int, _ y: Int, _ z: Int) -> SCNVector3 {
        SCNVector3(
            CGFloat(x) - CGFloat(MascotVoxels.width) / 2,
            CGFloat(z) - CGFloat(MascotVoxels.height) / 2,
            CGFloat(MascotVoxels.depth) / 2 - CGFloat(y)
        )
    }

    /// Every face between a filled cell and an empty one. Eye cells count as visor here,
    /// so the visor stays closed behind the eyes when they blink.
    private static let shell: SCNGeometry = {
        var vertices: [SCNVector3] = [], normals: [SCNVector3] = []
        var indices: [Character: [Int32]] = ["w": [], "g": [], "k": []]
        // Each side: the neighbour to test, the outward normal in scene space, and the
        // four corners of that face as offsets from the cell.
        let sides: [(step: (Int, Int, Int), normal: SCNVector3, corners: [(Int, Int, Int)])] = [
            ((1, 0, 0), SCNVector3(1, 0, 0), [(1, 0, 0), (1, 1, 0), (1, 1, 1), (1, 0, 1)]),
            ((-1, 0, 0), SCNVector3(-1, 0, 0), [(0, 1, 0), (0, 0, 0), (0, 0, 1), (0, 1, 1)]),
            ((0, -1, 0), SCNVector3(0, 0, 1), [(0, 0, 0), (1, 0, 0), (1, 0, 1), (0, 0, 1)]),
            ((0, 1, 0), SCNVector3(0, 0, -1), [(1, 1, 0), (0, 1, 0), (0, 1, 1), (1, 1, 1)]),
            ((0, 0, 1), SCNVector3(0, 1, 0), [(0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1)]),
            ((0, 0, -1), SCNVector3(0, -1, 0), [(0, 1, 0), (1, 1, 0), (1, 0, 0), (0, 0, 0)]),
        ]
        for z in 0..<MascotVoxels.height {
            for y in 0..<MascotVoxels.depth {
                for x in 0..<MascotVoxels.width {
                    var kind = cell(x, y, z)
                    if kind == "." { continue }
                    if kind == "c" { kind = "k" }
                    for side in sides where cell(x + side.step.0, y + side.step.1, z + side.step.2) == "." {
                        let base = Int32(vertices.count)
                        for corner in side.corners {
                            vertices.append(point(x + corner.0, y + corner.1, z + corner.2))
                            normals.append(side.normal)
                        }
                        indices[kind]?.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
                    }
                }
            }
        }
        let kinds: [(Character, NSColor, NSColor, CGFloat)] = [
            ("w", NSColor(white: 0.96, alpha: 1), NSColor(white: 0.5, alpha: 1), 0.5),
            ("g", NSColor(white: 0.80, alpha: 1), NSColor(white: 0.3, alpha: 1), 0.3),
            ("k", NSColor(white: 0.07, alpha: 1), NSColor(white: 0.9, alpha: 1), 0.9),
        ]
        let geometry = SCNGeometry(
            sources: [SCNGeometrySource(vertices: vertices), SCNGeometrySource(normals: normals)],
            elements: kinds.map { SCNGeometryElement(indices: indices[$0.0] ?? [], primitiveType: .triangles) }
        )
        geometry.materials = kinds.map { _, diffuse, specular, shininess in
            let material = SCNMaterial()
            material.lightingModel = .blinn
            material.diffuse.contents = diffuse
            material.specular.contents = specular
            material.shininess = shininess
            return material
        }
        return geometry
    }()

    /// One box per eye, standing slightly proud of the visor. The source model's left eye
    /// is missing a corner, so both use the right eye's shape, mirrored.
    private static let eyeBoxes: [(center: SCNVector3, size: SCNVector3)] = {
        var low = (x: Int.max, y: Int.max, z: Int.max), high = (x: Int.min, y: Int.min, z: Int.min)
        for z in 0..<MascotVoxels.height {
            for y in 0..<MascotVoxels.depth {
                for x in (MascotVoxels.width / 2 + 1)..<MascotVoxels.width where cell(x, y, z) == "c" {
                    low = (min(low.x, x), min(low.y, y), min(low.z, z))
                    high = (max(high.x, x + 1), max(high.y, y + 1), max(high.z, z + 1))
                }
            }
        }
        let near = point(low.x, low.y, low.z), far = point(high.x, high.y, high.z)
        let size = SCNVector3(far.x - near.x, far.y - near.y, 0.3)
        let center = SCNVector3((near.x + far.x) / 2, (near.y + far.y) / 2, near.z + 0.05)
        return [(center, size), (SCNVector3(-center.x, center.y, center.z), size)]
    }()
}
