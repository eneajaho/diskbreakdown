import CoreGraphics

/// Squarified treemap layout (Bruls, Huizing, van Wijk): splits a rectangle into rectangles whose areas are
/// proportional to `values`, keeping them as close to square as it can. Values must be sorted largest first.
enum Squarify {
    static func layout(_ values: [Double], in rect: CGRect) -> [CGRect] {
        let total = values.reduce(0, +)
        guard total > 0, rect.width > 0, rect.height > 0 else { return values.map { _ in .zero } }
        let scale = rect.width * rect.height / total
        var areas = values.map { $0 * scale }[...]
        var out: [CGRect] = []
        var free = rect

        func worst(_ row: [Double], side: Double) -> Double {
            let sum = row.reduce(0, +)
            guard let mx = row.max(), let mn = row.min(), sum > 0, mn > 0 else { return .infinity }
            return max(side * side * mx / (sum * sum), (sum * sum) / (side * side * mn))
        }

        while let first = areas.first {
            let side = min(free.width, free.height)
            var row = [first]
            areas = areas.dropFirst()
            while let next = areas.first, worst(row + [next], side: side) <= worst(row, side: side) {
                row.append(next)
                areas = areas.dropFirst()
            }
            let sum = row.reduce(0, +)
            if free.width >= free.height {
                let width = free.height > 0 ? sum / free.height : 0
                var y = free.minY
                for area in row {
                    let height = width > 0 ? area / width : 0
                    out.append(CGRect(x: free.minX, y: y, width: width, height: height))
                    y += height
                }
                free = CGRect(x: free.minX + width, y: free.minY, width: max(0, free.width - width), height: free.height)
            } else {
                let height = free.width > 0 ? sum / free.width : 0
                var x = free.minX
                for area in row {
                    let width = height > 0 ? area / height : 0
                    out.append(CGRect(x: x, y: free.minY, width: width, height: height))
                    x += width
                }
                free = CGRect(x: free.minX, y: free.minY + height, width: free.width, height: max(0, free.height - height))
            }
        }
        return out
    }
}
