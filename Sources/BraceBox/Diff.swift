import Foundation

let BLANK = Int32.min

/// Structural, side-by-side diff of two documents. Objects are matched by key (so key order
/// doesn't matter); arrays are aligned with Myers' algorithm on subtree hashes, and changed
/// elements are diffed recursively. The result is a list of aligned rows.
final class DiffResult {
    let left: JSONModel, right: JSONModel
    let leftName: String, rightName: String
    /// Row items per side: node, `~node` for a closing bracket, or BLANK.
    private(set) var rowL = [Int32](), rowR = [Int32]()
    /// 0 same, 1 changed, 2 removed (left only), 3 added (right only).
    private(set) var status = [UInt8]()
    private(set) var blocks = [Int32](), blockEnds = [Int32]()
    private(set) var changed = 0, added = 0, removed = 0
    let lineL: [Int32], lineR: [Int32]

    private var ha = [UInt64](), hb = [UInt64]()

    init(left: JSONModel, right: JSONModel, leftName: String, rightName: String) {
        self.left = left; self.right = right
        self.leftName = leftName; self.rightName = rightName
        lineL = left.nodeLines(); lineR = right.nodeLines()
        ha = DiffResult.hashes(left); hb = DiffResult.hashes(right)
        if left.root >= 0 && right.root >= 0 { pair(left.root, right.root) }
        ha = []; hb = []
        var prev: UInt8 = 0
        for (i, s) in status.enumerated() {
            switch s { case 1: changed += 1; case 2: removed += 1; case 3: added += 1; default: break }
            if s != 0 && prev == 0 { blocks.append(Int32(i)) }
            if s == 0 && prev != 0 { blockEnds.append(Int32(i)) }
            prev = s
        }
        if prev != 0 { blockEnds.append(Int32(status.count)) }
    }

    var rowCount: Int { status.count }
    var isIdentical: Bool { blocks.isEmpty }

    func line(side: Int, _ item: Int32) -> Int32 {
        let m = side == 0 ? left : right, ln = side == 0 ? lineL : lineR
        return item >= 0 ? ln[item] : ln[~item] + m.lines[~item] - 1
    }

    // MARK: Hashing

    private static func fnv(_ p: UnsafePointer<UInt8>, _ n: Int, _ seed: UInt64) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325 ^ seed
        for i in 0..<n { h = (h ^ UInt64(p[i])) &* 0x100000001b3 }
        return h
    }

    private static func mix(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E3779B97F4A7C15
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    /// Subtree hash per node. Object hashes ignore key order.
    static func hashes(_ m: JSONModel) -> [UInt64] {
        var h = [UInt64](repeating: 0, count: m.nodeCount)
        var order = [Int32]()
        order.reserveCapacity(m.nodeCount)
        m.walk { n, _ in order.append(n) }
        let p = UnsafePointer(m.store.ptr)
        for n in order.reversed() {
            switch m.kind[n] {
            case K_STR: h[n] = mix(fnv(p + Int(m.valOff[n]), Int(m.valLen[n]), 3))
            case K_NUM: h[n] = mix(fnv(p + Int(m.valOff[n]), Int(m.valLen[n]), 5))
            case K_TRUE: h[n] = 0x1111
            case K_FALSE: h[n] = 0x2222
            case K_NULL: h[n] = 0x3333
            case K_ARR:
                var x: UInt64 = 0xA5A5_0000 &+ UInt64(m.count[n])
                var c = m.first[n]
                while c >= 0 { x = mix(x ^ h[c]); c = m.next[c] }
                h[n] = x
            default:
                var x: UInt64 = 0
                var c = m.first[n]
                while c >= 0 {
                    let k = fnv(p + Int(m.keyOff[c]), Int(m.keyLen[c]), 9)
                    x = x &+ mix(k &* 31 ^ h[c])
                    c = m.next[c]
                }
                h[n] = mix(x ^ 0x0B1E_C700 ^ UInt64(m.count[n]))
            }
        }
        return h
    }

    // MARK: Building rows

    private func push(_ l: Int32, _ r: Int32, _ s: UInt8) {
        rowL.append(l); rowR.append(r); status.append(s)
    }

    private static func subtreeRows(_ m: JSONModel, _ n0: Int32, _ out: inout [Int32]) {
        var stack = [Int32]()
        var n = n0
        outer: while true {
            out.append(n)
            if m.kind[n] <= K_ARR && m.count[n] > 0 { stack.append(n); n = m.first[n]; continue }
            while true {
                if stack.isEmpty { return }
                let nx = m.next[n]
                if nx >= 0 { n = nx; continue outer }
                let c = stack.removeLast()
                out.append(~c)
                n = c
            }
        }
    }

    private func one(_ side: Int, _ n: Int32) {
        var rows = [Int32]()
        DiffResult.subtreeRows(side == 0 ? left : right, n, &rows)
        for r in rows { side == 0 ? push(r, BLANK, 2) : push(BLANK, r, 3) }
    }

    private func change(_ x: Int32, _ y: Int32) {
        var a = [Int32](), b = [Int32]()
        DiffResult.subtreeRows(left, x, &a)
        DiffResult.subtreeRows(right, y, &b)
        for i in 0..<max(a.count, b.count) {
            let l = i < a.count ? a[i] : BLANK, r = i < b.count ? b[i] : BLANK
            push(l, r, l != BLANK && r != BLANK ? 1 : l != BLANK ? 2 : 3)
        }
    }

    private func pair(_ x: Int32, _ y: Int32) {
        let a = left, b = right
        let kx = a.kind[x], ky = b.kind[y]
        let cx = kx <= K_ARR, cy = ky <= K_ARR
        if cx && cy && kx == ky {
            let nx = a.count[x], ny = b.count[y]
            if nx == 0 || ny == 0 {
                if nx == 0 && ny == 0 { push(x, y, 0) } else { change(x, y) }
                return
            }
            push(x, y, 0)
            if kx == K_OBJ { objectChildren(x, y) } else { arrayChildren(x, y) }
            push(~x, ~y, 0)
            return
        }
        if !cx && !cy {
            push(x, y, a.sameLiteral(x, b, y) ? 0 : 1)
            return
        }
        change(x, y)
    }

    private func objectChildren(_ x: Int32, _ y: Int32) {
        let a = left, b = right
        var index = [Data: Int32]()
        var c = b.first[y]
        while c >= 0 {
            let k = Data(bytes: b.store.ptr + Int(b.keyOff[c]), count: Int(b.keyLen[c]))
            if index[k] == nil { index[k] = c }
            c = b.next[c]
        }
        var matched = Set<Int32>()
        c = a.first[x]
        while c >= 0 {
            let k = Data(bytes: a.store.ptr + Int(a.keyOff[c]), count: Int(a.keyLen[c]))
            if let d = index.removeValue(forKey: k) {
                matched.insert(d)
                pair(c, d)
            } else {
                one(0, c)
            }
            c = a.next[c]
        }
        c = b.first[y]
        while c >= 0 {
            if !matched.contains(c) { one(1, c) }
            c = b.next[c]
        }
    }

    private func arrayChildren(_ x: Int32, _ y: Int32) {
        let ca = left.children(x), cb = right.children(y)
        let hx = ca.map { ha[$0] }, hy = cb.map { hb[$0] }
        let n = ca.count, m = cb.count
        var s = 0
        while s < n && s < m && hx[s] == hy[s] { s += 1 }
        var e = 0
        while e < n - s && e < m - s && hx[n - 1 - e] == hy[m - 1 - e] { e += 1 }

        for i in 0..<s { pair(ca[i], cb[i]) }

        let total = (n - s - e) + (m - s - e)
        let budget = max(64, min(2000, 60_000_000 / max(total, 1)))
        var ops = DiffResult.myers(hx, s, n - e, hy, s, m - e, maxD: budget)
        if ops == nil {
            var fallback: [(Int, Int)] = []
            let k = min(n - s - e, m - s - e)
            for i in 0..<k { fallback.append((s + i, s + i)) }
            for i in (s + k)..<(n - e) { fallback.append((i, -1)) }
            for j in (s + k)..<(m - e) { fallback.append((-1, j)) }
            ops = fallback
        }
        var dels = [Int](), ins = [Int]()
        func flush() {
            let k = min(dels.count, ins.count)
            for q in 0..<k { pair(ca[dels[q]], cb[ins[q]]) }
            for q in k..<dels.count { one(0, ca[dels[q]]) }
            for q in k..<ins.count { one(1, cb[ins[q]]) }
            dels.removeAll(keepingCapacity: true); ins.removeAll(keepingCapacity: true)
        }
        for (i, j) in ops! {
            if i >= 0 && j >= 0 { flush(); pair(ca[i], cb[j]) }
            else if i >= 0 { dels.append(i) }
            else { ins.append(j) }
        }
        flush()

        for i in 0..<e { pair(ca[n - e + i], cb[m - e + i]) }
    }

    /// Myers' O(ND) diff of A[a0..<a1] vs B[b0..<b1]. Returns (i, j) pairs: both set = equal,
    /// j == -1 = delete, i == -1 = insert. nil if the edit distance exceeds `maxD`.
    static func myers(_ A: [UInt64], _ a0: Int, _ a1: Int, _ B: [UInt64], _ b0: Int, _ b1: Int, maxD: Int) -> [(Int, Int)]? {
        let N = a1 - a0, M = b1 - b0
        if N <= 0 { return (b0..<max(b0, b1)).map { (-1, $0) } }
        if M <= 0 { return (a0..<a1).map { ($0, -1) } }
        let MAX = min(N + M, maxD)
        let off = MAX + 1
        var V = [Int32](repeating: 0, count: 2 * MAX + 3)
        var trace: [[Int32]] = []
        for d in 0...MAX {
            trace.append(Array(V[(off - d - 1)...(off + d + 1)]))
            var k = -d
            while k <= d {
                var x = Int((k == -d || (k != d && V[off + k - 1] < V[off + k + 1])) ? V[off + k + 1] : V[off + k - 1] + 1)
                var y = x - k
                while x < N && y < M && A[a0 + x] == B[b0 + y] { x += 1; y += 1 }
                V[off + k] = Int32(x)
                if x >= N && y >= M { return backtrack(trace, d, N, M, a0, b0) }
                k += 2
            }
        }
        return nil
    }

    private static func backtrack(_ trace: [[Int32]], _ D: Int, _ N: Int, _ M: Int, _ a0: Int, _ b0: Int) -> [(Int, Int)] {
        var ops: [(Int, Int)] = []
        var x = N, y = M
        var d = D
        while d > 0 {
            let v = trace[d]
            let k = x - y
            func g(_ kk: Int) -> Int { Int(v[kk + d + 1]) }
            let pk = (k == -d || (k != d && g(k - 1) < g(k + 1))) ? k + 1 : k - 1
            let px = g(pk), py = px - pk
            while x > px && y > py { x -= 1; y -= 1; ops.append((a0 + x, b0 + y)) }
            if x == px { y -= 1; ops.append((-1, b0 + y)) } else { x -= 1; ops.append((a0 + x, -1)) }
            d -= 1
        }
        while x > 0 && y > 0 { x -= 1; y -= 1; ops.append((a0 + x, b0 + y)) }
        return ops.reversed()
    }
}
