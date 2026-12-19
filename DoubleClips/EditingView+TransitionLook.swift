import CoreImage
import UIKit

// MARK: - The "look" stack shared by the clip pipeline and data-driven transition styles
//
// `streakStack` is the part of ClipCompositor.place that works on the picture AFTER it sits in canvas space: edge
// fill, edge slide, squeeze, motion blur, blur. `looked` applies a whole ClipAnimationFrame to a plain full-canvas
// picture (what the transition style tiles use; the real render goes through `place`, which does the same things
// about the clip's own pivot instead of the canvas centre).

extension EditingView.ClipCompositor {
    
    /// `placed` is the clip's picture in canvas space (Core Image's y axis points up). `canvas` is the output rect.
    static func streakStack(_ picture: CIImage, anim: ClipAnimationFrame, canvas: CGRect, opaque: Bool = false) -> CIImage {
        var placed = picture
        guard placed.extent.width.isFinite, placed.extent.height.isFinite, !placed.extent.isEmpty else { return placed }
        
        // Edge fill (iOS only): the picture's edge pixels cover the whole canvas, so a shrunken picture leaves no
        // black margin (CapCut's Glitch Blur shrinks A and B without showing one).
        if anim.edgeFill > 0.5 {
            placed = placed.clampedToExtent().cropped(to: canvas)
        }
        
        // Edge slide (iOS only): the picture slides inside its own box, the edge pixels stretch into the gap.
        // `edgeSlide` is horizontal (+ = right), `edgeSlideY` vertical (+ = down; Core Image's y points up).
        let slide = CGFloat(anim.edgeSlideFraction) * canvas.width
        let slideY = -CGFloat(anim.edgeSlideYFraction) * canvas.height
        if abs(slide) > 0.5 || abs(slideY) > 0.5 {
            let box = placed.extent
            placed = placed.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: slide, y: slideY))
                .cropped(to: box)
        }
        
        // Squeeze (iOS only): the picture is compressed horizontally toward its anchor (0 = left edge, 1 = right
        // edge) and the edge pixels smear into the space it leaves, like being pulled into a black hole.
        let squeeze = CGFloat(anim.squeezeX)
        if abs(squeeze - 1) > 0.002 {
            let box = placed.extent
            let anchorX = box.minX + CGFloat(anim.squeezeAnchor) * box.width
            let about = CGAffineTransform(translationX: -anchorX, y: 0)
                .concatenating(CGAffineTransform(scaleX: squeeze, y: 1))
                .concatenating(CGAffineTransform(translationX: anchorX, y: 0))
            placed = placed.clampedToExtent().transformed(by: about).cropped(to: box)
        }
        
        // Motion blur (iOS only): streaks along `blurAngle` (0 = horizontal), edges clamped so the picture
        // doesn't fade at its border.
        let streak = CGFloat(anim.motionBlurWidthFraction) * canvas.width
        if streak > 0.5 {
            let box = placed.extent
            let radius = streak * Constants.MOTION_BLUR_RADIUS_FACTOR
            // Long streaks (Shake Slide reaches most of the canvas width) are blurred on a shrunken copy: the filter is
            // happiest below about 60 px, and the result is smooth anyway.
            let shrink = max(1, radius / 60)
            let down = CGAffineTransform(scaleX: 1 / shrink, y: 1 / shrink)
            let up = CGAffineTransform(scaleX: shrink, y: shrink)
            placed = placed.clampedToExtent()
                .transformed(by: down)
                .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: radius / shrink,
                                                             kCIInputAngleKey: CGFloat(anim.blurAngleDegrees) * .pi / 180])
                .transformed(by: up)
                .cropped(to: box)
        }
        
        // Pixelate (iOS only): square blocks, a fraction of the canvas width, lined up with the picture's corner.
        let block = CGFloat(anim.pixelateWidthFraction) * canvas.width
        if block > 1.5 {
            let box = placed.extent
            placed = placed.clampedToExtent()
                .applyingFilter("CIPixellate", parameters: [kCIInputCenterKey: CIVector(x: box.minX, y: box.minY),
                                                            kCIInputScaleKey: block])
                .cropped(to: box)
        }
        
        // Shapes: reveals, 3D turn, twirl, slices, light... (see ShapeFx)
        placed = ShapeFx.apply(placed, anim: anim, canvas: canvas, opaque: opaque)
        
        // Blur sigma is a fraction of the canvas WIDTH, applied to the drawn layer in canvas pixels.
        let sigma = CGFloat(anim.blurWidthFraction) * canvas.width
        if sigma > 0.25 {
            // A picture that covers the canvas keeps its edges solid (as on Android and desktop); a smaller one gets soft edges.
            let box = placed.extent
            let covers = box.insetBy(dx: -1, dy: -1).contains(canvas)
            placed = (covers ? placed.clampedToExtent() : placed)
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: sigma])
            if covers { placed = placed.cropped(to: box) }
        }
        return placed
    }
    
    /// A plain full-canvas picture with a frame's channels applied (tiles / previews, and effects: `opaque`, whatever a shape uncovers is black).
    static func looked(_ image: CIImage, anim: ClipAnimationFrame, canvas: CGRect, opaque: Bool = false) -> CIImage {
        var out = colorAdjusted(image, EditingView.VideoProperties(), anim: anim)
        if anim.hasWarp { out = warped(out, anim: anim) }
        
        let scale = CGFloat(anim.scale)
        let angle = CGFloat(anim.rotationDegrees) * .pi / 180
        let shiftX = CGFloat(anim.offsetX) * canvas.width
        let shiftY = -CGFloat(anim.offsetY) * canvas.height          // offsetY is + = down, Core Image's y points up
        if scale != 1 || angle != 0 || shiftX != 0 || shiftY != 0 {
            let transform = CGAffineTransform(translationX: -canvas.midX, y: -canvas.midY)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(rotationAngle: -angle))
                .concatenating(CGAffineTransform(translationX: canvas.midX + shiftX, y: canvas.midY + shiftY))
            out = out.transformed(by: transform)
        }
        return streakStack(out, anim: anim, canvas: canvas, opaque: opaque).cropped(to: canvas)
    }
    
    /// Modes "mask" and "crop": the two finished pictures through the style's mask.
    static func maskBlend(_ a: CIImage, _ b: CIImage, style: TransitionStyle, progress p: CGFloat, canvas: CGRect) -> CIImage {
        guard let mask = style.mask else { return b }
        if style.crop {
            // Crop styles: A inside a shrinking shape, then B inside a growing one, on black (xfade circlecrop / rectcrop).
            let picture = Double(p) < style.cut ? a : b
            let black = CIImage(color: .black).cropped(to: canvas)
            return masked(picture, over: black, mask: transitionMask(mask, progress: p, canvas: canvas)).cropped(to: canvas)
        }
        let reveal = mask.op == "distance"
            ? distanceMask(a, b, mask: mask, progress: p, canvas: canvas)
            : transitionMask(mask, progress: p, canvas: canvas)
        return masked(b, over: a, mask: reveal).cropped(to: canvas)
    }
    
    /// The data-driven blend: one picture, A before the style's cut and B after it, each with its side's look.
    static func dataDrivenBlend(_ from: CIImage, _ to: CIImage, style: TransitionStyle,
                                progress p: CGFloat, canvas: CGRect) -> CIImage {
        if style.mask != nil {
            let a = style.from.channels.isEmpty ? from : looked(from, anim: style.from.evaluate(Float(p)), canvas: canvas)
            let b = style.to.channels.isEmpty ? to : looked(to, anim: style.to.evaluate(Float(p)), canvas: canvas)
            return maskBlend(a, b, style: style, progress: p, canvas: canvas)
        }
        if style.layers {
            // Both pictures for the whole window, B over A (or A over B, when the style says so).
            let a = looked(from, anim: style.from.evaluate(Float(p)), canvas: canvas)
            let b = looked(to, anim: style.to.evaluate(Float(p)), canvas: canvas)
            return (style.fromOnTop ? a.composited(over: b) : b.composited(over: a)).cropped(to: canvas)
        }
        let showFrom = Double(p) < style.cut
        let frame = (showFrom ? style.from : style.to).evaluate(Float(p))
        return looked(showFrom ? from : to, anim: frame, canvas: canvas)
    }
}
