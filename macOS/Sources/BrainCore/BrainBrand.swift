// Generated from Nunito at OpenType wght=900 by scripts/generate-brand-glyph.swift.
// Glyph source copyright 2014 The Nunito Project Authors.
// Font source and SIL Open Font License 1.1 are in Brand/Nunito/.
import CoreGraphics

public enum BrainBrand {
    public static let marketingTitle = "Brain: Meetings Transcription"
    public static let displayName = "Brain"
    public static let glyphAspectRatio: CGFloat = 0.847251773

    public static func glyphPath(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0.135394504, y: -0.000000000))
        path.addQuadCurve(to: CGPoint(x: 0.034785018, y: 0.034785018), control: CGPoint(x: 0.069570035, y: -0.000000000))
        path.addQuadCurve(to: CGPoint(x: 0.000000000, y: 0.135394504), control: CGPoint(x: 0.000000000, y: 0.069570035))
        path.addLine(to: CGPoint(x: 0.000000000, y: 0.864605496))
        path.addQuadCurve(to: CGPoint(x: 0.034785018, y: 0.965214982), control: CGPoint(x: 0.000000000, y: 0.930429965))
        path.addQuadCurve(to: CGPoint(x: 0.135394504, y: 1.000000000), control: CGPoint(x: 0.069570035, y: 1.000000000))
        path.addLine(to: CGPoint(x: 0.482158688, y: 1.000000000))
        path.addQuadCurve(to: CGPoint(x: 0.665414450, y: 0.968339982), control: CGPoint(x: 0.589849291, y: 1.000000000))
        path.addQuadCurve(to: CGPoint(x: 0.780895390, y: 0.878523936), control: CGPoint(x: 0.740979610, y: 0.936679965))
        path.addQuadCurve(to: CGPoint(x: 0.820811170, y: 0.741334220), control: CGPoint(x: 0.820811170, y: 0.820367908))
        path.addQuadCurve(to: CGPoint(x: 0.770589539, y: 0.590846631), control: CGPoint(x: 0.820811170, y: 0.653257979))
        path.addQuadCurve(to: CGPoint(x: 0.634109043, y: 0.506272163), control: CGPoint(x: 0.720367908, y: 0.528435284))
        path.addLine(to: CGPoint(x: 0.634109043, y: 0.529343972))
        path.addQuadCurve(to: CGPoint(x: 0.791810727, y: 0.446753103), control: CGPoint(x: 0.736369681, y: 0.510128546))
        path.addQuadCurve(to: CGPoint(x: 0.847251773, y: 0.283953901), control: CGPoint(x: 0.847251773, y: 0.383377660))
        path.addQuadCurve(to: CGPoint(x: 0.753102837, y: 0.076218972), control: CGPoint(x: 0.847251773, y: 0.152437943))
        path.addQuadCurve(to: CGPoint(x: 0.495944149, y: -0.000000000), control: CGPoint(x: 0.658953901, y: -0.000000000))
        path.closeSubpath()
        path.move(to: CGPoint(x: 0.248736702, y: 0.191023936))
        path.addLine(to: CGPoint(x: 0.460571809, y: 0.191023936))
        path.addQuadCurve(to: CGPoint(x: 0.566644504, y: 0.218650266), control: CGPoint(x: 0.533488475, y: 0.191023936))
        path.addQuadCurve(to: CGPoint(x: 0.599800532, y: 0.301529255), control: CGPoint(x: 0.599800532, y: 0.246276596))
        path.addQuadCurve(to: CGPoint(x: 0.566644504, y: 0.384663121), control: CGPoint(x: 0.599800532, y: 0.357291667))
        path.addQuadCurve(to: CGPoint(x: 0.460571809, y: 0.412034574), control: CGPoint(x: 0.533488475, y: 0.412034574))
        path.addLine(to: CGPoint(x: 0.248736702, y: 0.412034574))
        path.closeSubpath()
        path.move(to: CGPoint(x: 0.248736702, y: 0.603058511))
        path.addLine(to: CGPoint(x: 0.434640957, y: 0.603058511))
        path.addQuadCurve(to: CGPoint(x: 0.539494681, y: 0.628357713), control: CGPoint(x: 0.506538121, y: 0.603058511))
        path.addQuadCurve(to: CGPoint(x: 0.572451241, y: 0.706471631), control: CGPoint(x: 0.572451241, y: 0.653656915))
        path.addQuadCurve(to: CGPoint(x: 0.539494681, y: 0.784131206), control: CGPoint(x: 0.572451241, y: 0.759286348))
        path.addQuadCurve(to: CGPoint(x: 0.434640957, y: 0.808976064), control: CGPoint(x: 0.506538121, y: 0.808976064))
        path.addLine(to: CGPoint(x: 0.248736702, y: 0.808976064))
        path.closeSubpath()
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / glyphAspectRatio, y: rect.height)
        return path.copy(using: &transform)!
    }

    public static func drawMark(in context: CGContext, rect: CGRect, recording: Bool, circleFraction: CGFloat = 0.9) {
        context.saveGState()
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        let circle = rect.insetBy(dx: rect.width * (1 - circleFraction) / 2, dy: rect.height * (1 - circleFraction) / 2)
        context.fillEllipse(in: circle)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        if recording {
            context.fillEllipse(in: rect.insetBy(dx: rect.width * 0.34, dy: rect.height * 0.34))
        } else {
            let height = circle.height * 0.5
            let width = height * glyphAspectRatio
            let glyph = CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
            context.addPath(glyphPath(in: glyph))
            context.fillPath()
        }
        context.restoreGState()
    }
}
