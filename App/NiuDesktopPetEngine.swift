import CoreGraphics
import Foundation

struct NiuPetRenderItem: Equatable {
    let petID: UUID
    let state: NiuPetStateRecord
    let frameIndex: Int
    /// 桌宠显示框中心（输出画面左上角为原点，y 向下）。
    let center: CGPoint
    let boxSide: CGFloat
}

/// 弹跳桌宠的纯逻辑引擎：位置/速度/屏幕边缘反弹、桌宠间圆形碰撞分离与弹性反弹、
/// 基础状态轮播、每只桌宠独立顺序/随机切换、碰撞反应状态临时覆盖并恢复。
/// 不参与 H.264 编解码，也不触碰 CarPlay 处理链路。
final class NiuDesktopPetEngine {
    private struct RuntimePet {
        let config: NiuPetConfig
        var baseIndex: Int
        var baseElapsed: Double
        var reactionStateID: UUID?
        var reactionElapsed: Double
        var position: CGPoint
        var velocity: CGVector
        let boxSide: CGFloat
        let radius: CGFloat
        var lastStateChangeAt: Double
    }

    private struct PairKey: Hashable {
        let first: UUID
        let second: UUID
        init(_ a: UUID, _ b: UUID) {
            if a.uuidString <= b.uuidString {
                first = a; second = b
            } else {
                first = b; second = a
            }
        }
    }

    private let canvasWidth: CGFloat
    private let canvasHeight: CGFloat
    private let fixedSeed: UInt64?
    private var rng: UInt64 = 0x9E37_79B9_7F4A_7C15
    private var pets: [RuntimePet] = []
    private var started = false
    private var lastUpdate = -Double.infinity
    private var pairTouching: Set<PairKey> = []
    private var pairCooldown: [PairKey: Double] = [:]

    private let stateChangeCooldown: Double = 0.35
    private let pairEventCooldown: Double = 0.30
    private let collisionRestitution: CGFloat = 0.96
    private let physicsSubstep: Double = 0.025

    init(flock: NiuDesktopPetFlock, width: Int, height: Int, randomSeed: UInt64? = nil) {
        canvasWidth = max(1, CGFloat(width))
        canvasHeight = max(1, CGFloat(height))
        fixedSeed = randomSeed
        if let randomSeed { rng = randomSeed }
        let minSide = min(canvasWidth, canvasHeight)
        pets = flock.renderablePets.map { config in
            let percent = min(max(config.sizePercent, 10), 70)
            let boxSide = max(8, minSide * CGFloat(percent) / 100)
            return RuntimePet(config: config,
                              baseIndex: 0,
                              baseElapsed: 0,
                              reactionStateID: nil,
                              reactionElapsed: 0,
                              position: .zero,
                              velocity: .zero,
                              boxSide: boxSide,
                              radius: boxSide * 0.46,
                              lastStateChangeAt: -.infinity)
        }
    }

    var hasPets: Bool { !pets.isEmpty }
    var petCount: Int { pets.count }

    /// 每次静止动态层从关闭切到开启时调用：重置位置、方向、基础状态和反应状态。
    func reset(at now: Double) {
        started = true
        lastUpdate = now
        pairTouching.removeAll()
        pairCooldown.removeAll()
        if let fixedSeed { rng = fixedSeed } else {
            rng = UInt64.random(in: 0...UInt64.max) ^ UInt64(now * 1000)
            if rng == 0 { rng = 0x9E37_79B9_7F4A_7C15 }
        }
        for index in pets.indices {
            pets[index].baseIndex = 0
            pets[index].baseElapsed = 0
            pets[index].reactionStateID = nil
            pets[index].reactionElapsed = 0
            pets[index].lastStateChangeAt = -.infinity
        }
        guard !pets.isEmpty else { return }
        placePets()
        relaxOverlaps(iterations: 24)
        pairTouching.removeAll()
        for i in 0..<pets.count {
            for j in (i + 1)..<pets.count {
                let dx = pets[j].position.x - pets[i].position.x
                let dy = pets[j].position.y - pets[i].position.y
                let minDistance = pets[i].radius + pets[j].radius
                if dx * dx + dy * dy < minDistance * minDistance {
                    pairTouching.insert(PairKey(pets[i].config.id, pets[j].config.id))
                }
            }
        }
    }

    private func placePets() {
        let count = pets.count
        guard count > 0 else { return }
        if count == 1 {
            let half = pets[0].boxSide / 2
            let left = min(max(4, canvasWidth - pets[0].boxSide - 4), max(4, canvasWidth * 0.18))
            let top = min(max(4, canvasHeight - pets[0].boxSide - 4), max(4, canvasHeight * 0.20))
            pets[0].position = clampedPoint(CGPoint(x: left + half, y: top + half), for: pets[0])
            let angle = 34.0 * Double.pi / 180.0
            let speed = speedFor(pets[0].config)
            pets[0].velocity = CGVector(dx: speed * CGFloat(cos(angle)), dy: speed * CGFloat(sin(angle)))
            return
        }
        let baseAngle = randomUnit() * 2 * Double.pi
        for index in 0..<count {
            let half = pets[index].boxSide / 2
            let minY = min(half, canvasHeight / 2)
            let maxY = max(minY, canvasHeight - half)
            let minX = min(half, canvasWidth / 2)
            let maxX = max(minX, canvasWidth - half)
            var placed = false
            for _ in 0..<220 {
                let x = minX + (maxX - minX) * CGFloat(randomUnit())
                let y = minY + (maxY - minY) * CGFloat(randomUnit())
                var free = true
                for other in 0..<index {
                    let dx = x - pets[other].position.x
                    let dy = y - pets[other].position.y
                    let needed = pets[index].radius + pets[other].radius + 4
                    if dx * dx + dy * dy < needed * needed {
                        free = false
                        break
                    }
                }
                if free {
                    pets[index].position = CGPoint(x: x, y: y)
                    placed = true
                    break
                }
            }
            if !placed {
                let columns = max(1, Int(ceil(sqrt(Double(count)))))
                let rows = max(1, Int(ceil(Double(count) / Double(columns))))
                let column = index % columns
                let row = (index / columns) % rows
                let cellWidth = canvasWidth / CGFloat(columns)
                let cellHeight = canvasHeight / CGFloat(rows)
                let point = CGPoint(x: (CGFloat(column) + 0.5) * cellWidth,
                                    y: (CGFloat(row) + 0.5) * cellHeight)
                pets[index].position = clampedPoint(point, for: pets[index])
            }
            let speed = speedFor(pets[index].config)
            let angle = baseAngle
                + Double(index) * 2 * Double.pi / Double(count)
                + (randomUnit() - 0.5) * 0.44
            pets[index].velocity = CGVector(dx: speed * CGFloat(cos(angle)),
                                            dy: speed * CGFloat(sin(angle)))
        }
    }

    private func relaxOverlaps(iterations: Int) {
        guard pets.count > 1 else { return }
        for _ in 0..<iterations {
            var moved = false
            for i in 0..<pets.count {
                for j in (i + 1)..<pets.count {
                    let dx = pets[j].position.x - pets[i].position.x
                    let dy = pets[j].position.y - pets[i].position.y
                    let minDistance = pets[i].radius + pets[j].radius
                    let distanceSquared = dx * dx + dy * dy
                    guard distanceSquared < minDistance * minDistance else { continue }
                    let distance = sqrt(max(distanceSquared, 0.0001))
                    let nx: CGFloat = distanceSquared > 0.000001 ? dx / distance : 1
                    let ny: CGFloat = distanceSquared > 0.000001 ? dy / distance : 0
                    let push = (minDistance - distance) * 0.5
                    pets[i].position.x -= nx * push
                    pets[i].position.y -= ny * push
                    pets[j].position.x += nx * push
                    pets[j].position.y += ny * push
                    pets[i].position = clampedPoint(pets[i].position, for: pets[i])
                    pets[j].position = clampedPoint(pets[j].position, for: pets[j])
                    moved = true
                }
            }
            if !moved { break }
        }
    }

    private func clampedPoint(_ point: CGPoint, for pet: RuntimePet) -> CGPoint {
        let half = min(pet.boxSide / 2, min(canvasWidth, canvasHeight) / 2)
        let minX = min(half, canvasWidth / 2)
        let maxX = max(minX, canvasWidth - half)
        let minY = min(half, canvasHeight / 2)
        let maxY = max(minY, canvasHeight - half)
        return CGPoint(x: min(max(point.x, minX), maxX),
                       y: min(max(point.y, minY), maxY))
    }

    private func speedFor(_ config: NiuPetConfig) -> CGFloat {
        let speed = CGFloat(min(max(config.initialSpeed, 40), 320))
        return speed * canvasHeight / 480.0
    }

    // MARK: - 时间推进

    /// 按绝对时间 `now` 推进到当前时刻；暂停后恢复最多补 0.3 秒，避免画面跳变。
    func advance(to now: Double) {
        guard !pets.isEmpty else { return }
        if !started || now < lastUpdate {
            reset(at: now)
            return
        }
        let rawDelta = now - lastUpdate
        guard rawDelta > 0 else { return }
        lastUpdate = now
        let delta = min(rawDelta, 0.30)
        let steps = max(1, Int(ceil(delta / physicsSubstep)))
        let step = delta / Double(steps)
        var time = now - delta
        for _ in 0..<steps {
            time += step
            stepOnce(dt: step, at: time)
        }
    }

    private func stepOnce(dt: Double, at now: Double) {
        // 1. 状态计时：反应状态播一遍后恢复基础状态，期间基础进度暂停。
        for index in pets.indices {
            if let reactionID = pets[index].reactionStateID {
                guard let state = pets[index].config.states.first(where: { $0.id == reactionID }) else {
                    pets[index].reactionStateID = nil
                    pets[index].reactionElapsed = 0
                    continue
                }
                pets[index].reactionElapsed += dt
                if pets[index].reactionElapsed >= state.playDuration {
                    pets[index].reactionStateID = nil
                    pets[index].reactionElapsed = 0
                }
            } else {
                pets[index].baseElapsed += dt
                let states = pets[index].config.states
                guard !states.isEmpty else { continue }
                let current = states[min(pets[index].baseIndex, states.count - 1)]
                if pets[index].config.autoAdvance, states.count > 1 {
                    if pets[index].baseElapsed >= current.playDuration {
                        advanceBase(index, at: now)
                    }
                } else {
                    let cycle = current.cycleDuration
                    if cycle > 0, pets[index].baseElapsed >= cycle {
                        pets[index].baseElapsed = pets[index].baseElapsed
                            .truncatingRemainder(dividingBy: cycle)
                    }
                }
            }
        }

        // 2. 移动与屏幕边缘反弹。
        for index in pets.indices {
            pets[index].position.x += pets[index].velocity.dx * CGFloat(dt)
            pets[index].position.y += pets[index].velocity.dy * CGFloat(dt)
            let half = min(pets[index].boxSide / 2, min(canvasWidth, canvasHeight) / 2)
            let minX = min(half, canvasWidth / 2)
            let maxX = max(minX, canvasWidth - half)
            let minY = min(half, canvasHeight / 2)
            let maxY = max(minY, canvasHeight - half)
            if pets[index].position.x < minX {
                pets[index].position.x = minX + (minX - pets[index].position.x)
                pets[index].velocity.dx = abs(pets[index].velocity.dx)
            } else if pets[index].position.x > maxX {
                pets[index].position.x = maxX - (pets[index].position.x - maxX)
                pets[index].velocity.dx = -abs(pets[index].velocity.dx)
            }
            if pets[index].position.y < minY {
                pets[index].position.y = minY + (minY - pets[index].position.y)
                pets[index].velocity.dy = abs(pets[index].velocity.dy)
            } else if pets[index].position.y > maxY {
                pets[index].position.y = maxY - (pets[index].position.y - maxY)
                pets[index].velocity.dy = -abs(pets[index].velocity.dy)
            }
            pets[index].position = clampedPoint(pets[index].position, for: pets[index])
        }

        // 3. 桌宠间圆形碰撞：位置分离 + 等质量弹性反弹 + 新接触事件。
        guard pets.count > 1 else { return }
        for i in 0..<pets.count {
            for j in (i + 1)..<pets.count {
                let key = PairKey(pets[i].config.id, pets[j].config.id)
                let dx = pets[j].position.x - pets[i].position.x
                let dy = pets[j].position.y - pets[i].position.y
                let minDistance = pets[i].radius + pets[j].radius
                let distanceSquared = dx * dx + dy * dy
                let touchThreshold = minDistance + 1
                if distanceSquared >= touchThreshold * touchThreshold {
                    pairTouching.remove(key)
                    continue
                }
                guard distanceSquared < minDistance * minDistance else { continue }
                let distance = sqrt(max(distanceSquared, 0.0001))
                let nx: CGFloat = distanceSquared > 0.000001 ? dx / distance : 1
                let ny: CGFloat = distanceSquared > 0.000001 ? dy / distance : 0
                let overlap = minDistance - distance
                pets[i].position.x -= nx * overlap * 0.5
                pets[i].position.y -= ny * overlap * 0.5
                pets[j].position.x += nx * overlap * 0.5
                pets[j].position.y += ny * overlap * 0.5
                pets[i].position = clampedPoint(pets[i].position, for: pets[i])
                pets[j].position = clampedPoint(pets[j].position, for: pets[j])

                let relativeX = pets[j].velocity.dx - pets[i].velocity.dx
                let relativeY = pets[j].velocity.dy - pets[i].velocity.dy
                let normalVelocity = relativeX * nx + relativeY * ny
                if normalVelocity < 0 {
                    let impulse = -(1 + collisionRestitution) * normalVelocity / 2
                    pets[i].velocity.dx -= impulse * nx
                    pets[i].velocity.dy -= impulse * ny
                    pets[j].velocity.dx += impulse * nx
                    pets[j].velocity.dy += impulse * ny
                }

                if !pairTouching.contains(key) {
                    pairTouching.insert(key)
                    if (pairCooldown[key] ?? -.infinity) <= now {
                        pairCooldown[key] = now + pairEventCooldown
                        triggerCollision(i, at: now)
                        triggerCollision(j, at: now)
                    }
                }
            }
        }
        if pairCooldown.count > 160 {
            pairCooldown = pairCooldown.filter { $0.value > now - 5 }
        }
    }

    private func advanceBase(_ index: Int, at now: Double) {
        let states = pets[index].config.states
        guard !states.isEmpty else { return }
        if states.count > 1 {
            if pets[index].config.orderMode == .sequential {
                pets[index].baseIndex = (pets[index].baseIndex + 1) % states.count
            } else {
                var next = Int(randomUnit() * Double(states.count - 1))
                if next >= states.count - 1 { next = states.count - 1 }
                if next >= pets[index].baseIndex { next += 1 }
                pets[index].baseIndex = min(max(next, 0), states.count - 1)
            }
        } else {
            pets[index].baseIndex = 0
        }
        pets[index].baseElapsed = 0
        pets[index].lastStateChangeAt = now
    }

    private func triggerCollision(_ index: Int, at now: Double) {
        guard pets[index].reactionStateID == nil else { return }
        guard now - pets[index].lastStateChangeAt >= stateChangeCooldown else { return }
        let states = pets[index].config.states
        guard !states.isEmpty else { return }
        if let reactionID = pets[index].config.reactionStateID,
           states.contains(where: { $0.id == reactionID }) {
            // 临时覆盖播放一次，播完恢复碰撞前的基础状态与进度。
            pets[index].reactionStateID = reactionID
            pets[index].reactionElapsed = 0
            pets[index].lastStateChangeAt = now
            return
        }
        if !pets[index].config.autoAdvance {
            advanceBase(index, at: now)
        }
    }

    // MARK: - 渲染查询

    func renderItems(at now: Double? = nil) -> [NiuPetRenderItem] {
        if let now { advance(to: now) }
        var items: [NiuPetRenderItem] = []
        items.reserveCapacity(pets.count)
        for pet in pets {
            let states = pet.config.states
            guard !states.isEmpty else { continue }
            let state: NiuPetStateRecord
            let elapsed: Double
            let looping: Bool
            if let reactionID = pet.reactionStateID,
               let reaction = states.first(where: { $0.id == reactionID }) {
                state = reaction
                elapsed = pet.reactionElapsed
                looping = false
            } else {
                state = states[min(max(pet.baseIndex, 0), states.count - 1)]
                elapsed = pet.baseElapsed
                looping = !pet.config.autoAdvance || states.count == 1
            }
            let frameIndex = self.frameIndex(for: state, elapsed: elapsed, looping: looping)
            items.append(NiuPetRenderItem(petID: pet.config.id, state: state,
                                          frameIndex: frameIndex, center: pet.position,
                                          boxSide: pet.boxSide))
        }
        return items
    }

    private func frameIndex(for state: NiuPetStateRecord, elapsed: Double, looping: Bool) -> Int {
        guard state.frameCount > 1 else { return 0 }
        if looping {
            let fps = max(1, state.framesPerSecond)
            let index = Int(max(0, elapsed) * fps) % state.frameCount
            return max(0, index)
        }
        let duration = max(0.001, state.playDuration)
        let progress = min(max(0, elapsed / duration), 0.999999)
        return min(state.frameCount - 1, max(0, Int(progress * Double(state.frameCount))))
    }

    private func randomUnit() -> Double {
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        return Double((rng >> 11) & 0xFFFF_FFFF_FFFF) / Double(0x1_0000_0000_0000)
    }
}
