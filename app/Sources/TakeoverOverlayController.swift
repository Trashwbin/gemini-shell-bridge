import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore

// MARK: - Ego-Inspired Native Metal Agent Takeover Border Overlay

let GSBTakeoverStateNotification = Notification.Name("com.gemini-shell-bridge.takeoverState")

private struct TakeoverShaderUniforms {
  var resolution: SIMD2<Float>
  var outerStroke: Float
  var outerBlur: Float
  var outerRadius: Float
  var outerFade: Float
  var outerScrollOffset: Float
  var innerStroke: Float
  var innerBlur: Float
  var innerRadius: Float
  var innerFade: Float
  var innerScrollOffset: Float
  var outerAccent: SIMD4<Float>
  var innerAccent: SIMD4<Float>
  var sweepA: SIMD4<Float>       // x, y: origin; z: radius; w: band opacity
  var sweepB: SIMD4<Float>       // x: lead feather; y: tail; z: bend amp; w: elapsed sec
  var sweepColorA: SIMD4<Float>
  var sweepColorB: SIMD4<Float>
  var sweepColorC: SIMD4<Float>
  var sweepD: SIMD4<Float>       // x: squash; y: half straight mid; z: dips/px; w: active (0 or 1)
  var rimBoost: Float
  var scrim: Float
  var masterAlpha: Float
  var time: Float
}

private let takeoverMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
  float2 resolution;
  float outerStroke;
  float outerBlur;
  float outerRadius;
  float outerFade;
  float outerScrollOffset;
  float innerStroke;
  float innerBlur;
  float innerRadius;
  float innerFade;
  float innerScrollOffset;
  float4 outerAccent;
  float4 innerAccent;
  float4 sweepA;
  float4 sweepB;
  float4 sweepColorA;
  float4 sweepColorB;
  float4 sweepColorC;
  float4 sweepD;
  float rimBoost;
  float scrim;
  float masterAlpha;
  float time;
};

struct VertexOut {
  float4 position [[position]];
};

vertex VertexOut takeoverVertex(uint vid [[vertex_id]]) {
  float2 verts[3] = {
    float2(-1.0, -1.0),
    float2( 3.0, -1.0),
    float2(-1.0,  3.0)
  };
  VertexOut out;
  out.position = float4(verts[vid], 0.0, 1.0);
  return out;
}

static inline float hash21(float2 p) {
  float2 q = fract(p * float2(0.3183099, 0.3678794)) + 0.1;
  q = q + dot(q, q + 19.19);
  return fract(q.x * q.y);
}

static inline float sq(float x) {
  return x * x;
}

static inline float scrimAlpha(float fromBottom) {
  if (fromBottom < 0.18) {
    return mix(0.28, 0.18, fromBottom / 0.18);
  }
  if (fromBottom < 0.36) {
    return mix(0.18, 0.075, (fromBottom - 0.18) / 0.18);
  }
  if (fromBottom < 0.48) {
    return mix(0.075, 0.02, (fromBottom - 0.36) / 0.12);
  }
  return mix(0.02, 0.0, clamp((fromBottom - 0.48) / 0.08, 0.0, 1.0));
}

static inline float ringDist(float2 pIn, float2 res, float radius) {
  float r = max(radius, 0.0);
  float2 halfRes = res * 0.5;
  if (r <= 0.5) {
    float2 d = halfRes - abs(pIn - halfRes);
    return min(d.x, d.y);
  }
  // Match Apple's .continuous (squircle) window corner curve so the luminous rim
  // hugs CAMetalLayer's native continuous mask cleanly on macOS 26 Tahoe and earlier.
  float rEff = min(r * 1.08, min(halfRes.x, halfRes.y));
  float2 p = abs(pIn - halfRes) - (halfRes - float2(rEff));
  float2 q = max(p, float2(0.0));
  const float n = 2.38;
  float outside = pow(pow(q.x, n) + pow(q.y, n), 1.0 / n);
  float inside = min(max(p.x, p.y), 0.0);
  return -(outside + inside - rEff);
}

fragment float4 takeoverFragment(VertexOut in [[stage_in]],
                                 constant Uniforms &u [[buffer(0)]]) {
  // Convert Metal top-left position to bottom-left fragcoord so sweep rises upward from bottom.
  float2 fragcoord = float2(in.position.x, u.resolution.y - in.position.y);

  // Analytical inward distance from rounded window border (d >= 0 inside, d < 0 outside corners).
  float dIn = ringDist(fragcoord, u.resolution, u.outerRadius);
  float insideMask = smoothstep(-0.75, 0.75, dIn);
  if (insideMask <= 0.001) {
    return float4(0.0);
  }

  float dPos = max(dIn, 0.0);
  float rimWidth = max(u.innerStroke, 2.0);
  float auraSpread = max(u.outerBlur, 8.0);

  // Crisp luminous border stroke + velvety exponential inward aura (clearly visible on Light & Dark mode).
  float crispRim = exp(-sq(dPos / rimWidth));
  float softAura = exp(-dPos / auraSpread);
  float outerMask = clamp(crispRim * 0.96 + softAura * 0.62, 0.0, 1.0);

  float reveal = 1.0;
  float4 band = float4(0.0);
  if (u.sweepD.w > 0.5) {
    float2 q = fragcoord - u.sweepA.xy;
    float2 v = float2(max(abs(q.x * u.sweepD.x) - u.sweepD.y, 0.0), q.y);
    float l = max(length(v), 0.001);
    float2 grad = float2(v.x * sign(q.x) * u.sweepD.x, v.y) / l;
    float g = max(length(grad), 0.001);
    float along = q.x * u.sweepD.z;
    float wt = u.sweepB.w;
    float bend = 0.6 * sin(along * 0.0062 + wt * 1.3)
               + 0.4 * sin(along * 0.0131 - wt * 1.7 + 1.9);
    float d = (l - u.sweepA.z) / g + u.sweepB.z * bend;
    float lead = max(u.sweepB.x, 1.0);
    float tail = max(u.sweepB.y, 1.0);

    reveal = 1.0 - smoothstep(-lead * 0.7, lead * 0.5, d);

    if (u.sweepA.w > 0.001 && d < lead) {
      float lobes = 0.5 + 0.5 * sin(along * 0.0088 + wt * 1.5)
                              * cos(along * 0.0041 - wt * 0.8 + 1.1);
      float a;
      if (d >= 0.0) {
        float k = 1.0 - d / lead;
        a = k * k * k * (k * (k * 6.0 - 15.0) + 10.0);
      } else {
        float tt = clamp(-d / (tail * mix(0.55, 1.25, lobes)), 0.0, 1.0);
        a = pow(1.0 - tt, 2.0);
      }
      a = a * u.sweepA.w * mix(0.24, 0.88, outerMask);

      float dc = d * u.sweepD.z;
      float tailDips = tail * u.sweepD.z;
      float w1 = 0.5 + 0.5 * sin(along * 0.0047 + wt * 0.8 + dc * 0.006);
      float3 col = mix(u.sweepColorA.rgb, u.sweepColorB.rgb, w1);
      col = mix(col, u.sweepColorC.rgb, 0.75 * clamp(-dc / max(tailDips * 0.7, 1.0), 0.0, 1.0));
      col = mix(col, float3(1.0), 0.45 * exp(-sq((dc + 6.0) / 18.0)));
      band = float4(col * a, a);
    }
  }

  // Animated flowing electric-blue / cyan / violet perimeter gradient.
  float angle = atan2(fragcoord.y - u.resolution.y * 0.5, fragcoord.x - u.resolution.x * 0.5);
  float flow1 = 0.5 + 0.5 * sin(angle * 2.0 + u.time * 2.2);
  float flow2 = 0.5 + 0.5 * cos(angle * 3.0 - u.time * 1.6 + (fragcoord.y + u.outerScrollOffset) * 0.003);
  float3 borderCol = mix(u.outerAccent.rgb, u.sweepColorB.rgb, flow1 * 0.65);
  borderCol = mix(borderCol, u.sweepColorC.rgb, flow2 * 0.45);
  // Brighten the innermost crisp core toward cool white-cyan so it pops on dark & light backgrounds.
  float3 rimCol = mix(borderCol, float3(0.76, 0.95, 1.0), crispRim * 0.52);

  float pulse = 0.86 + 0.14 * sin(u.time * 3.1 + angle);
  float rimAlpha = clamp(crispRim * 0.96 * pulse * reveal * u.rimBoost, 0.0, 1.0);
  float auraAlpha = clamp(softAura * 0.52 * pulse * reveal * u.rimBoost, 0.0, 0.78);
  float glowAlpha = clamp(rimAlpha + auraAlpha * (1.0 - rimAlpha), 0.0, 1.0);
  float3 glowRgb = mix(borderCol, rimCol, crispRim);
  float4 glow = float4(glowRgb * glowAlpha, glowAlpha);

  float fromBottom = clamp(fragcoord.y / max(u.resolution.y, 1.0), 0.0, 1.0);
  float scrim = scrimAlpha(fromBottom) * clamp(u.scrim, 0.0, 1.0) * 0.45;
  glow = glow + float4(0.0, 0.0, 0.0, scrim) * (1.0 - glow.a);

  float4 finalCol = band + glow * (1.0 - band.a);
  return finalCol * clamp(u.masterAlpha, 0.0, 1.0) * insideMask;
}
"""

private final class TakeoverOverlayPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

private final class TakeoverMetalView: NSView {
  private let metalLayer = CAMetalLayer()
  private var device: MTLDevice?
  private var commandQueue: MTLCommandQueue?
  private var pipelineState: MTLRenderPipelineState?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .duringViewResize
    setupMetal()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func makeBackingLayer() -> CALayer {
    return metalLayer
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    metalLayer.frame = bounds
    CATransaction.commit()
  }

  private func setupMetal() {
    guard let dev = MTLCreateSystemDefaultDevice(),
          let queue = dev.makeCommandQueue() else {
      fputs("[\(ts())] [overlay] Metal unavailable; takeover border animation disabled\n", stderr)
      return
    }
    metalLayer.device = dev
    metalLayer.pixelFormat = .bgra8Unorm
    metalLayer.framebufferOnly = true
    metalLayer.isOpaque = false
    metalLayer.backgroundColor = NSColor.clear.cgColor
    metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0

    do {
      let lib = try dev.makeLibrary(source: takeoverMetalShaderSource, options: nil)
      guard let vfn = lib.makeFunction(name: "takeoverVertex"),
            let ffn = lib.makeFunction(name: "takeoverFragment") else {
        return
      }
      let desc = MTLRenderPipelineDescriptor()
      desc.vertexFunction = vfn
      desc.fragmentFunction = ffn
      desc.colorAttachments[0].pixelFormat = .bgra8Unorm
      desc.colorAttachments[0].isBlendingEnabled = false
      pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
      device = dev
      commandQueue = queue
    } catch {
      fputs("[\(ts())] [overlay] Metal shader compile failed: \(error)\n", stderr)
    }
  }

  var isReady: Bool {
    device != nil && commandQueue != nil && pipelineState != nil
  }

  func updateDrawableSize(boundsSize: CGSize, scale: CGFloat, cornerRadius: CGFloat) {
    let s = max(scale, 1.0)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if metalLayer.frame.size != boundsSize {
      metalLayer.frame = CGRect(origin: .zero, size: boundsSize)
    }
    if metalLayer.contentsScale != s {
      metalLayer.contentsScale = s
    }
    if metalLayer.cornerRadius != cornerRadius {
      metalLayer.cornerRadius = cornerRadius
    }
    if metalLayer.cornerCurve != .continuous {
      metalLayer.cornerCurve = .continuous
    }
    if !metalLayer.masksToBounds {
      metalLayer.masksToBounds = true
    }
    CATransaction.commit()
    let pxW = max(1, Int((boundsSize.width * s).rounded()))
    let pxH = max(1, Int((boundsSize.height * s).rounded()))
    if Int(metalLayer.drawableSize.width) != pxW || Int(metalLayer.drawableSize.height) != pxH {
      metalLayer.drawableSize = CGSize(width: pxW, height: pxH)
    }
  }

  func render(uniforms: TakeoverShaderUniforms) {
    guard let queue = commandQueue,
          let pipeline = pipelineState,
          let drawable = metalLayer.nextDrawable() else {
      return
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

    guard let cmdBuf = queue.makeCommandBuffer(),
          let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
      return
    }
    enc.setRenderPipelineState(pipeline)
    var u = uniforms
    enc.setFragmentBytes(&u, length: MemoryLayout<TakeoverShaderUniforms>.stride, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    cmdBuf.present(drawable)
    cmdBuf.commit()
  }
}

private final class TakeoverCapsuleView: NSView {
  static let notchHeight: CGFloat = 32.0
  static let attentionMaxWidth: CGFloat = 276.0
  private static let shoulderRadius: CGFloat = 11.0
  private static let bottomRadius: CGFloat = 13.0

  private static let takeoverFillColor = NSColor(red: 0.055, green: 0.062, blue: 0.088, alpha: 0.94).cgColor
  private static let takeoverRimColor = NSColor(red: 0.28, green: 0.80, blue: 1.0, alpha: 0.48).cgColor
  private static let attentionFillColor = NSColor(red: 0.068, green: 0.062, blue: 0.055, alpha: 0.95).cgColor
  private static let attentionHoverFillColor = NSColor(red: 0.11, green: 0.095, blue: 0.075, alpha: 0.97).cgColor
  private static let attentionRimColor = NSColor(red: 1.0, green: 0.72, blue: 0.25, alpha: 0.60).cgColor
  private static let attentionHoverRimColor = NSColor(red: 1.0, green: 0.78, blue: 0.36, alpha: 0.85).cgColor

  var onTap: (() -> Void)?

  private let fillLayer = CAShapeLayer()
  private let rimLayer = CAShapeLayer()
  private let iconBadge = NSView()
  private let iconView = NSImageView()
  private let brandLabel = NSTextField(labelWithString: "GSB")
  private let countPillBg = NSView()
  private let countLabel = NSTextField(labelWithString: "1")
  private let statusLabel = NSTextField(labelWithString: L10n.t("takeover.default"))
  private let chevronView = NSImageView()
  private var trackingArea: NSTrackingArea?
  private var isInteractive = false
  private var isHovered = false
  private var isExpanded = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    wantsLayer = true
    autoresizingMask = [.width, .height]

    fillLayer.fillColor = Self.takeoverFillColor
    fillLayer.strokeColor = nil
    layer?.addSublayer(fillLayer)

    rimLayer.fillColor = nil
    rimLayer.strokeColor = Self.takeoverRimColor
    rimLayer.lineWidth = 1.0
    rimLayer.lineCap = .round
    rimLayer.lineJoin = .round
    layer?.addSublayer(rimLayer)

    iconBadge.wantsLayer = true
    iconBadge.layer?.cornerRadius = 10
    iconBadge.layer?.masksToBounds = true
    iconBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
    iconBadge.translatesAutoresizingMaskIntoConstraints = false

    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconBadge.addSubview(iconView)

    if let customPath = Bundle.main.path(forResource: "CapsuleIcon", ofType: "png"),
       let customImg = NSImage(contentsOfFile: customPath) {
      iconView.image = customImg
      iconView.imageScaling = .scaleProportionallyUpOrDown
      NSLayoutConstraint.activate([
        iconView.topAnchor.constraint(equalTo: iconBadge.topAnchor),
        iconView.bottomAnchor.constraint(equalTo: iconBadge.bottomAnchor),
        iconView.leadingAnchor.constraint(equalTo: iconBadge.leadingAnchor),
        iconView.trailingAnchor.constraint(equalTo: iconBadge.trailingAnchor),
      ])
    } else {
      if let sym = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "GSB") {
        let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        iconView.image = sym.withSymbolConfiguration(cfg)
      }
      iconView.contentTintColor = NSColor(red: 0.14, green: 0.52, blue: 1.0, alpha: 1.0)
      NSLayoutConstraint.activate([
        iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
        iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
      ])
    }

    NSLayoutConstraint.activate([
      iconBadge.widthAnchor.constraint(equalToConstant: 20),
      iconBadge.heightAnchor.constraint(equalToConstant: 20),
    ])

    brandLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    brandLabel.textColor = NSColor.white.withAlphaComponent(0.96)
    brandLabel.setContentHuggingPriority(.required, for: .horizontal)
    brandLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

    countPillBg.wantsLayer = true
    countPillBg.layer?.cornerRadius = 8
    countPillBg.layer?.cornerCurve = .continuous
    countPillBg.layer?.backgroundColor = NSColor(red: 1.0, green: 0.65, blue: 0.18, alpha: 0.92).cgColor
    countPillBg.translatesAutoresizingMaskIntoConstraints = false
    countPillBg.isHidden = true

    countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
    countLabel.textColor = NSColor(red: 0.08, green: 0.06, blue: 0.04, alpha: 1.0)
    countLabel.alignment = .center
    countLabel.setContentHuggingPriority(.required, for: .horizontal)
    countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    countLabel.translatesAutoresizingMaskIntoConstraints = false
    countPillBg.addSubview(countLabel)

    NSLayoutConstraint.activate([
      countPillBg.heightAnchor.constraint(equalToConstant: 16),
      countPillBg.widthAnchor.constraint(greaterThanOrEqualToConstant: 16),
      countLabel.leadingAnchor.constraint(equalTo: countPillBg.leadingAnchor, constant: 4.5),
      countLabel.trailingAnchor.constraint(equalTo: countPillBg.trailingAnchor, constant: -4.5),
      countLabel.centerYAnchor.constraint(equalTo: countPillBg.centerYAnchor),
    ])

    statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
    statusLabel.textColor = NSColor.white.withAlphaComponent(0.68)
    statusLabel.lineBreakMode = .byTruncatingTail
    statusLabel.maximumNumberOfLines = 1
    statusLabel.usesSingleLineMode = true
    statusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    chevronView.translatesAutoresizingMaskIntoConstraints = false
    chevronView.imageScaling = .scaleProportionallyDown
    chevronView.contentTintColor = NSColor.white.withAlphaComponent(0.72)
    chevronView.setContentHuggingPriority(.required, for: .horizontal)
    chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)
    chevronView.isHidden = true
    updateChevronSymbol(expanded: false)
    NSLayoutConstraint.activate([
      chevronView.widthAnchor.constraint(equalToConstant: 12),
      chevronView.heightAnchor.constraint(equalToConstant: 12),
    ])

    let row = NSStackView(views: [iconBadge, brandLabel, countPillBg, statusLabel, chevronView])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 6
    row.setCustomSpacing(5, after: brandLabel)
    row.setCustomSpacing(5, after: countPillBg)
    row.setCustomSpacing(4, after: statusLabel)
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    let sidePad = Self.shoulderRadius + 12.0
    NSLayoutConstraint.activate([
      row.centerXAnchor.constraint(equalTo: centerXAnchor),
      row.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -0.5),
      row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: sidePad),
      row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -sidePad),
    ])
  }

  private func updateChevronSymbol(expanded: Bool) {
    let name = expanded ? "chevron.up" : "chevron.down"
    if let sym = NSImage(systemSymbolName: name, accessibilityDescription: expanded ? L10n.t("common.collapse") : L10n.t("common.expand")) {
      let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
      chevronView.image = sym.withSymbolConfiguration(cfg)
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let existing = trackingArea {
      removeTrackingArea(existing)
    }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingArea = area
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    if isInteractive {
      addCursorRect(bounds, cursor: .pointingHand)
    }
  }

  override func mouseEntered(with event: NSEvent) {
    guard isInteractive else { return }
    isHovered = true
    updateVisualColors()
  }

  override func mouseExited(with event: NSEvent) {
    if isHovered {
      isHovered = false
      updateVisualColors()
    }
  }

  override func mouseUp(with event: NSEvent) {
    guard isInteractive else { return }
    let pt = convert(event.locationInWindow, from: nil)
    guard bounds.contains(pt) else { return }
    onTap?()
  }

  private func updateVisualColors() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if isInteractive {
      fillLayer.fillColor = isHovered ? Self.attentionHoverFillColor : Self.attentionFillColor
      rimLayer.strokeColor = isHovered ? Self.attentionHoverRimColor : Self.attentionRimColor
      chevronView.contentTintColor = NSColor.white.withAlphaComponent(isHovered ? 0.96 : 0.72)
    } else {
      fillLayer.fillColor = Self.takeoverFillColor
      rimLayer.strokeColor = Self.takeoverRimColor
    }
    CATransaction.commit()
  }

  override func layout() {
    super.layout()
    updateNotchPaths()
  }

  private func updateNotchPaths() {
    let w = bounds.width
    let h = bounds.height
    guard w > (Self.shoulderRadius + Self.bottomRadius) * 2.0 + 4.0, h > 8.0 else { return }

    let rOut = Self.shoulderRadius
    let rIn = Self.bottomRadius
    let y0: CGFloat = 0.5

    let fillPath = CGMutablePath()
    fillPath.move(to: CGPoint(x: 0, y: h))
    fillPath.addLine(to: CGPoint(x: w, y: h))
    fillPath.addArc(
      center: CGPoint(x: w, y: h - rOut),
      radius: rOut,
      startAngle: .pi / 2.0,
      endAngle: .pi,
      clockwise: false
    )
    fillPath.addArc(
      center: CGPoint(x: w - rOut - rIn, y: y0 + rIn),
      radius: rIn,
      startAngle: 0,
      endAngle: -.pi / 2.0,
      clockwise: true
    )
    fillPath.addArc(
      center: CGPoint(x: rOut + rIn, y: y0 + rIn),
      radius: rIn,
      startAngle: -.pi / 2.0,
      endAngle: -.pi,
      clockwise: true
    )
    fillPath.addArc(
      center: CGPoint(x: 0, y: h - rOut),
      radius: rOut,
      startAngle: 0,
      endAngle: .pi / 2.0,
      clockwise: false
    )
    fillPath.closeSubpath()

    // Open-contour rim along curved shoulders and bottom only (flat top fuses with window edge).
    let rimPath = CGMutablePath()
    rimPath.move(to: CGPoint(x: w, y: h))
    rimPath.addArc(
      center: CGPoint(x: w, y: h - rOut),
      radius: rOut,
      startAngle: .pi / 2.0,
      endAngle: .pi,
      clockwise: false
    )
    rimPath.addArc(
      center: CGPoint(x: w - rOut - rIn, y: y0 + rIn),
      radius: rIn,
      startAngle: 0,
      endAngle: -.pi / 2.0,
      clockwise: true
    )
    rimPath.addArc(
      center: CGPoint(x: rOut + rIn, y: y0 + rIn),
      radius: rIn,
      startAngle: -.pi / 2.0,
      endAngle: -.pi,
      clockwise: true
    )
    rimPath.addArc(
      center: CGPoint(x: 0, y: h - rOut),
      radius: rOut,
      startAngle: 0,
      endAngle: .pi / 2.0,
      clockwise: false
    )

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fillLayer.frame = bounds
    fillLayer.path = fillPath
    rimLayer.frame = bounds
    rimLayer.path = rimPath
    CATransaction.commit()
  }

  func setTakeoverMode(statusText: String) {
    let wasInteractive = isInteractive
    let modeChanged = isInteractive || !countPillBg.isHidden || !chevronView.isHidden || brandLabel.isHidden
    isInteractive = false
    isHovered = false
    isExpanded = false
    brandLabel.isHidden = false
    countPillBg.isHidden = true
    chevronView.isHidden = true
    statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
    statusLabel.textColor = NSColor.white.withAlphaComponent(0.68)
    toolTip = nil
    if statusLabel.stringValue != statusText {
      statusLabel.stringValue = statusText
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
    if modeChanged {
      updateVisualColors()
      if wasInteractive {
        window?.invalidateCursorRects(for: self)
      }
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
  }

  func setAttentionMode(items: [HumanAttentionItem], expanded: Bool) {
    guard let first = items.first else { return }
    let wasInteractive = isInteractive
    let countStr = "\(items.count)"
    let titleText = first.title
    let modeChanged = !isInteractive || countPillBg.isHidden || chevronView.isHidden || !brandLabel.isHidden || isExpanded != expanded
    isInteractive = true
    isExpanded = expanded
    brandLabel.isHidden = true
    countPillBg.isHidden = false
    chevronView.isHidden = false
    statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
    statusLabel.textColor = NSColor.white.withAlphaComponent(0.94)
    if countLabel.stringValue != countStr {
      countLabel.stringValue = countStr
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
    if statusLabel.stringValue != titleText {
      statusLabel.stringValue = titleText
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
    toolTip = items.count == 1 ? L10n.f("attention.tooltip_single", first.reasonLabel, first.title) : L10n.f("attention.tooltip_multi", items.count)
    if modeChanged {
      updateChevronSymbol(expanded: expanded)
      updateVisualColors()
      if !wasInteractive {
        window?.invalidateCursorRects(for: self)
      }
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
  }

  func setStatusText(_ text: String) {
    if !isInteractive && statusLabel.stringValue != text {
      statusLabel.stringValue = text
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
  }

  /// Compute natural single-line width so `.defaultLow` compression resistance on `statusLabel`
  /// never collapses the notch to the 164pt floor before reaching `maxWidth`.
  func preferredWidth(maxWidth: CGFloat) -> CGFloat {
    let sidePad = (Self.shoulderRadius + 12.0) * 2.0
    let probe = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 24.0)
    let textWidth = ceil(statusLabel.sizeThatFits(probe).width) + 4.0
    let contentWidth: CGFloat
    if isInteractive {
      let countW = max(16.0, ceil(countLabel.sizeThatFits(probe).width) + 9.0)
      // iconBadge(20) + 6 + countPill + 5 + statusLabel + 4 + chevron(12)
      contentWidth = 20.0 + 6.0 + countW + 5.0 + textWidth + 4.0 + 12.0
    } else {
      let brandW = ceil(brandLabel.sizeThatFits(probe).width) + 2.0
      // iconBadge(20) + 6 + brandLabel + 5 + statusLabel
      contentWidth = 20.0 + 6.0 + brandW + 5.0 + textWidth
    }
    return min(max(164.0, ceil(sidePad + contentWidth)), maxWidth)
  }
}

final class TakeoverOverlayController {
  static let shared = TakeoverOverlayController()
  static let defaultsKey = "GSBTakeoverOverlayEnabled"

  private let lock = NSLock()
  private var _enabled: Bool

  // Main-thread UI & animation state.
  private var panel: TakeoverOverlayPanel?
  private var metalView: TakeoverMetalView?
  private var capsulePanel: TakeoverOverlayPanel?
  private var capsuleView: TakeoverCapsuleView?
  private var drawerPanel: TakeoverOverlayPanel?
  private var drawerView: HumanAttentionDrawerView?
  private var globalClickMonitor: Any?
  private var localClickMonitor: Any?
  private var renderTimer: Timer?
  private var renderTimerInterval: TimeInterval = 0
  private var workspaceTokens: [NSObjectProtocol] = []
  private var distObserver: NSObjectProtocol?
  private var started = false

  private let waiterCheckQueue = DispatchQueue(label: "com.gemini-shell-bridge.waiter-check", qos: .utility)
  private var waiterCheckInFlight = false
  private var cachedHasOtherWaiters = false

  private var sustainedActive = false
  private var sustainedRevealWorkItem: DispatchWorkItem?
  private var pendingSustainedReason: String = ""
  private var pendingCustomStatusText: String? = nil
  private var pulseUntil: CFTimeInterval = 0
  private var idleGraceUntil: CFTimeInterval = 0
  private var graceCapUntil: CFTimeInterval = 0
  private var lastWaiterCheckTime: CFTimeInterval = 0
  private static let attentionRevealDebounce: CFTimeInterval = 0.25
  private static let sustainedRevealDebounce: TimeInterval = 0.12

  private var isCurrentlyVisible = false
  private var isAttentionModeVisible = false
  private var attentionRevealCandidateSince: CFTimeInterval = 0
  private var humanAttentionItems: [HumanAttentionItem] = []
  private var dismissedAttentionIds: Set<String> = []
  private var isAttentionDrawerExpanded = false
  private var animationStart: CFTimeInterval = 0
  private var sweepStart: CFTimeInterval = 0
  private var masterAlpha: Float = 0
  private var scrimLevel: Float = 0
  private var lastTickTime: CFTimeInterval = 0
  private var lastFrameSyncTime: CFTimeInterval = 0
  private var lastLockPollTime: CFTimeInterval = 0
  private var currentTargetFrame: NSRect = .zero
  private var currentTargetWindowNumber: Int = 0
  private var currentReason: String = ""
  private var currentStatusText: String = L10n.t("takeover.default")
  private var languageObserver: NSObjectProtocol?

  private static func displayLabel(for reason: String) -> String {
    switch reason {
    case "discover_remote": return L10n.t("takeover.discover_remote")
    case "sync_remote": return L10n.t("takeover.sync_remote")
    case "sync_gemini_skill": return L10n.t("takeover.sync_gemini_skill")
    case "auto_approve": return L10n.t("takeover.auto_approve")
    case "bg_reload": return L10n.t("takeover.bg_reload")
    case "bg_sweep": return L10n.t("takeover.bg_sweep")
    case "agent_dispatch": return L10n.t("takeover.agent_dispatch")
    case "agent_gc": return L10n.t("takeover.agent_gc")
    case "agent_models": return L10n.t("takeover.agent_models")
    case "session_scan": return L10n.t("takeover.session_scan")
    case "session_delete": return L10n.t("takeover.session_delete")
    case "session_open": return L10n.t("takeover.session_open")
    case "preregister": return L10n.t("takeover.preregister")
    case "model_guard": return L10n.t("takeover.model_guard")
    case "compaction_reattach": return L10n.t("takeover.compaction_reattach")
    case "hook_wake": return L10n.t("takeover.hook_wake")
    default: return L10n.t("takeover.default")
    }
  }

  private init() {
    if UserDefaults.standard.object(forKey: Self.defaultsKey) == nil {
      self._enabled = true
    } else {
      self._enabled = UserDefaults.standard.bool(forKey: Self.defaultsKey)
    }
  }

  deinit {
    if Thread.isMainThread {
      removeClickOutsideMonitorOnMain()
    }
  }

  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _enabled
  }

  func setEnabled(_ enabled: Bool, previewIfOn: Bool = false) {
    lock.lock()
    _enabled = enabled
    lock.unlock()
    UserDefaults.standard.set(enabled, forKey: Self.defaultsKey)
    fputs("[\(ts())] [overlay] enabled=\(enabled)\n", stderr)

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if !enabled {
        self.stopRenderAndHide()
      } else if previewIfOn {
        self.triggerPulseOnMain(duration: 2.5, reason: "preview", forceFreshSweep: true)
      }
    }
  }

  func start() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.started else { return }
      self.started = true
      self.installObserversOnMain()
    }
  }

  func stop() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.started = false
      self.removeObserversOnMain()
      self.stopRenderAndHide()
    }
  }

  /// Called when in-process or cross-process UI automation begins or ends.
  func setSustainedTakeover(_ active: Bool, reason: String = "") {
    guard isEnabled || !active else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let now = CACurrentMediaTime()
      let wasSustained = self.sustainedActive
      let isStillVisibleOnScreen = self.isCurrentlyVisible && self.masterAlpha >= 0.08
      if active {
        let isSpecificReason = !reason.isEmpty && reason != "lock_poll" && reason != "ipc_lock" && reason != "ipc_unlock" && reason != "ui_lock"
        if wasSustained || isStillVisibleOnScreen || now < self.idleGraceUntil || now < self.pulseUntil {
          self.sustainedRevealWorkItem?.cancel()
          self.sustainedRevealWorkItem = nil
          self.pendingSustainedReason = ""
          self.activateSustainedOnMain(reason: reason)
        } else {
          // Debounce initial reveal from hidden so sub-120ms no-op lock acquisitions
          // never flash the Metal border or notch.
          if isSpecificReason || self.pendingSustainedReason.isEmpty {
            self.pendingSustainedReason = reason
          }
          if self.sustainedRevealWorkItem == nil {
            let work = DispatchWorkItem { [weak self] in
              guard let self = self else { return }
              self.sustainedRevealWorkItem = nil
              guard self.isEnabled,
                    UiAutomationLock.shared.isLocallyHeld || UiAutomationLock.shared.isBusy() else {
                self.pendingSustainedReason = ""
                self.pendingCustomStatusText = nil
                return
              }
              let pending = self.pendingSustainedReason
              self.pendingSustainedReason = ""
              self.activateSustainedOnMain(reason: pending)
            }
            self.sustainedRevealWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sustainedRevealDebounce, execute: work)
          }
        }
      } else {
        self.sustainedRevealWorkItem?.cancel()
        self.sustainedRevealWorkItem = nil
        self.pendingSustainedReason = ""
        self.pendingCustomStatusText = nil
        self.sustainedActive = false
        if wasSustained || (isStillVisibleOnScreen && now < self.idleGraceUntil) {
          // Hold briefly across FIFO lock handoffs (in-process or cross-process) so the next
          // queued task takes over smoothly by updating only the notch title without blinking.
          self.idleGraceUntil = max(self.idleGraceUntil, now + 0.28)
          self.graceCapUntil = max(self.graceCapUntil, now + 1.2)
          self.lastWaiterCheckTime = 0
        }
      }
    }
  }

  private func activateSustainedOnMain(reason: String) {
    let now = CACurrentMediaTime()
    let isStillVisibleOnScreen = self.isCurrentlyVisible && self.masterAlpha >= 0.08
    self.sustainedActive = true
    self.idleGraceUntil = 0
    self.graceCapUntil = 0
    if let custom = self.pendingCustomStatusText {
      self.pendingCustomStatusText = nil
      self.currentReason = ""
      self.currentStatusText = custom
    } else if !reason.isEmpty && reason != "lock_poll" && reason != "ipc_lock" && reason != "ipc_unlock" && reason != "ui_lock" {
      self.currentReason = reason
      self.currentStatusText = Self.displayLabel(for: reason)
    } else if !isStillVisibleOnScreen {
      self.currentReason = reason
      self.currentStatusText = Self.displayLabel(for: reason)
    }
    self.capsuleView?.setStatusText(self.currentStatusText)
    self.lastLockPollTime = now
    // Only play the bottom-up rising sweep when appearing from hidden;
    // queued handoffs keep the glowing border continuous and only update the notch title.
    if !isStillVisibleOnScreen {
      self.beginFreshSweepOnMain()
    }
    self.ensureRenderLoopOnMain()
  }

  /// Update the live status label inside the top-center notch while a sustained takeover is active.
  func updateStatusText(_ text: String) {
    guard isEnabled else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.sustainedRevealWorkItem != nil {
        self.pendingCustomStatusText = text
      }
      self.currentReason = ""
      self.currentStatusText = text
      self.capsuleView?.setStatusText(text)
    }
  }

  /// Trigger a timed takeover glow pulse (e.g., auto-approve click, silent pre-send MCP injection, prefill).
  func triggerPulse(duration: TimeInterval = 2.0, reason: String = "") {
    guard isEnabled else { return }
    DispatchQueue.main.async { [weak self] in
      self?.triggerPulseOnMain(duration: duration, reason: reason, forceFreshSweep: false)
    }
  }

  /// Surface a conversation that requires human input/confirmation in the top-edge amber notch.
  func upsertHumanAttentionItem(
    convId: String,
    title: String,
    reasonKey: String,
    detail: String = "",
    scrollHint: Double? = nil
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.dismissedAttentionIds.contains(convId) { return }
      let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
      let displayTitle = cleanTitle.isEmpty ? L10n.t("attention.untitled_chat") : cleanTitle
      let newItem = HumanAttentionItem(
        convId: convId,
        title: displayTitle,
        reasonKey: reasonKey,
        detail: detail,
        detectedAt: Date(),
        scrollHint: scrollHint
      )
      if let idx = self.humanAttentionItems.firstIndex(where: { $0.convId == convId }) {
        self.humanAttentionItems[idx] = newItem
      } else {
        self.humanAttentionItems.insert(newItem, at: 0)
      }
      if self.isAttentionDrawerExpanded {
        self.refreshAttentionDrawerContentsOnMain()
      }
      if self.isEnabled {
        self.ensureRenderLoopOnMain()
      }
    }
  }

  /// Remove a conversation from the top-edge amber notch (e.g. user opened/replied or badge cleared).
  /// Pass `excludingReasonKeys` when passive view detection (`user_viewed`) should clear background
  /// reminders without wiping an active conversation's `attention.reason.reattach_draft` reminder.
  func removeHumanAttentionItem(
    convId: String,
    clearDismissed: Bool = false,
    excludingReasonKeys: Set<String> = []
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if clearDismissed {
        self.dismissedAttentionIds.remove(convId)
      }
      let before = self.humanAttentionItems.count
      self.humanAttentionItems.removeAll { item in
        item.convId == convId && !excludingReasonKeys.contains(item.reasonKey)
      }
      guard self.humanAttentionItems.count != before else { return }
      if self.humanAttentionItems.isEmpty {
        self.collapseAttentionDrawerOnMain()
      } else if self.isAttentionDrawerExpanded {
        self.refreshAttentionDrawerContentsOnMain()
      }
    }
  }

  // MARK: - Main-Thread Lifecycle & Observers

  private func installObserversOnMain() {
    let wsNc = NSWorkspace.shared.notificationCenter
    let act = wsNc.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self = self else { return }
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      self.handleFrontmostAppChanged(bundleId: app?.bundleIdentifier)
    }
    let hide = wsNc.addObserver(
      forName: NSWorkspace.didHideApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self = self else { return }
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
         app.bundleIdentifier == "com.google.GeminiMacOS" {
        self.handleFrontmostAppChanged(bundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
      }
    }
    let term = wsNc.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self = self else { return }
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
         app.bundleIdentifier == "com.google.GeminiMacOS" {
        self.handleFrontmostAppChanged(bundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
      }
    }
    workspaceTokens = [act, hide, term]

    distObserver = DistributedNotificationCenter.default().addObserver(
      forName: GSBTakeoverStateNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self = self else { return }
      let state = (note.object as? String) ?? ""
      if state == "active" {
        self.setSustainedTakeover(true, reason: "ipc_lock")
      } else if state.hasPrefix("active:") {
        let subReason = String(state.dropFirst("active:".count))
        self.setSustainedTakeover(true, reason: subReason.isEmpty ? "ipc_lock" : subReason)
      } else if state == "idle" {
        let stillHeld = UiAutomationLock.shared.isLocallyHeld || UiAutomationLock.shared.isBusy()
        self.setSustainedTakeover(stillHeld, reason: "ipc_unlock")
      }
    }
    languageObserver = NotificationCenter.default.addObserver(
      forName: AppLanguage.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.refreshLocalizedOverlayOnMain()
    }
  }

  private func refreshLocalizedOverlayOnMain() {
    if !currentReason.isEmpty {
      currentStatusText = Self.displayLabel(for: currentReason)
      capsuleView?.setStatusText(currentStatusText)
    }
    if !humanAttentionItems.isEmpty {
      if isAttentionModeVisible {
        capsuleView?.setAttentionMode(items: humanAttentionItems, expanded: isAttentionDrawerExpanded)
      }
      if isAttentionDrawerExpanded {
        refreshAttentionDrawerContentsOnMain()
      }
    }
  }

  private func removeObserversOnMain() {
    let wsNc = NSWorkspace.shared.notificationCenter
    for tok in workspaceTokens {
      wsNc.removeObserver(tok)
    }
    workspaceTokens.removeAll()
    if let obs = distObserver {
      DistributedNotificationCenter.default().removeObserver(obs)
      distObserver = nil
    }
    if let obs = languageObserver {
      NotificationCenter.default.removeObserver(obs)
      languageObserver = nil
    }
  }

  private func handleFrontmostAppChanged(bundleId: String?) {
    lastFrameSyncTime = 0
    if bundleId != "com.google.GeminiMacOS" && bundleId != Bundle.main.bundleIdentifier {
      collapseAttentionDrawerOnMain()
    }
  }

  private func triggerPulseOnMain(duration: TimeInterval, reason: String, forceFreshSweep: Bool) {
    guard isEnabled else { return }
    let now = CACurrentMediaTime()
    let isStillVisibleOnScreen = isCurrentlyVisible && masterAlpha >= 0.08
    let inSustainedOrGrace = sustainedActive || now < idleGraceUntil
    if !inSustainedOrGrace || forceFreshSweep {
      currentReason = reason
      currentStatusText = Self.displayLabel(for: reason)
      capsuleView?.setStatusText(currentStatusText)
    }
    pulseUntil = max(pulseUntil, now + max(0.6, duration))
    if !isStillVisibleOnScreen || forceFreshSweep {
      beginFreshSweepOnMain()
    }
    ensureRenderLoopOnMain()
  }

  private func beginFreshSweepOnMain() {
    let now = CACurrentMediaTime()
    if animationStart == 0 || masterAlpha < 0.05 {
      animationStart = now
    }
    sweepStart = now
    lastTickTime = now
  }

  private func ensurePanelOnMain() -> (TakeoverOverlayPanel, TakeoverMetalView)? {
    if let p = panel, let v = metalView {
      _ = ensureCapsulePanelOnMain()
      return (p, v)
    }
    let view = TakeoverMetalView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
    guard view.isReady else { return nil }
    view.autoresizingMask = [.width, .height]

    let p = TakeoverOverlayPanel(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = false
    p.ignoresMouseEvents = true
    p.hidesOnDeactivate = false
    p.isFloatingPanel = true
    p.level = .floating
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    p.contentView = view
    panel = p
    metalView = view
    _ = ensureCapsulePanelOnMain()
    return (p, view)
  }

  private func ensureCapsulePanelOnMain() -> (TakeoverOverlayPanel, TakeoverCapsuleView) {
    if let cp = capsulePanel, let cv = capsuleView {
      return (cp, cv)
    }
    let h = TakeoverCapsuleView.notchHeight
    let cv = TakeoverCapsuleView(frame: NSRect(x: 0, y: 0, width: 210, height: h))
    cv.setTakeoverMode(statusText: currentStatusText)
    cv.onTap = { [weak self] in
      self?.toggleAttentionDrawerOnMain()
    }

    let cp = TakeoverOverlayPanel(
      contentRect: NSRect(x: 0, y: 0, width: 210, height: h),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    cp.isOpaque = false
    cp.backgroundColor = .clear
    cp.hasShadow = true
    cp.ignoresMouseEvents = true
    cp.hidesOnDeactivate = false
    cp.isFloatingPanel = true
    cp.level = .floating
    cp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    cp.contentView = cv
    capsulePanel = cp
    capsuleView = cv
    return (cp, cv)
  }

  private func ensureDrawerPanelOnMain() -> (TakeoverOverlayPanel, HumanAttentionDrawerView) {
    if let dp = drawerPanel, let dv = drawerView {
      return (dp, dv)
    }
    let dv = HumanAttentionDrawerView(frame: NSRect(x: 0, y: 0, width: 300, height: 46))
    let dp = TakeoverOverlayPanel(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 46),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    dp.isOpaque = false
    dp.backgroundColor = .clear
    dp.hasShadow = true
    dp.ignoresMouseEvents = false
    dp.hidesOnDeactivate = false
    dp.isFloatingPanel = true
    dp.level = .floating
    dp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    dp.contentView = dv
    drawerPanel = dp
    drawerView = dv
    return (dp, dv)
  }

  private func toggleAttentionDrawerOnMain() {
    guard !humanAttentionItems.isEmpty else {
      collapseAttentionDrawerOnMain()
      return
    }
    if isAttentionDrawerExpanded {
      collapseAttentionDrawerOnMain()
    } else {
      isAttentionDrawerExpanded = true
      refreshAttentionDrawerContentsOnMain()
      installClickOutsideMonitorOnMain()
      if let cp = capsulePanel {
        updateAttentionDrawerFrameOnMain(capsulePanel: cp, needsReorder: true)
      }
      capsuleView?.setAttentionMode(items: humanAttentionItems, expanded: true)
    }
  }

  private func collapseAttentionDrawerOnMain() {
    let wasExpanded = isAttentionDrawerExpanded
    isAttentionDrawerExpanded = false
    removeClickOutsideMonitorOnMain()
    drawerPanel?.orderOut(nil)
    if wasExpanded && !humanAttentionItems.isEmpty && isAttentionModeVisible {
      capsuleView?.setAttentionMode(items: humanAttentionItems, expanded: false)
    }
  }

  private func refreshAttentionDrawerContentsOnMain() {
    let (_, dv) = ensureDrawerPanelOnMain()
    dv.configure(
      items: humanAttentionItems,
      onSelect: { [weak self] convId in
        self?.handleSelectAttentionItemOnMain(convId: convId)
      },
      onDismiss: { [weak self] convId in
        self?.handleDismissAttentionItemOnMain(convId: convId)
      }
    )
    if let cp = capsulePanel, isAttentionDrawerExpanded {
      updateAttentionDrawerFrameOnMain(capsulePanel: cp, needsReorder: false)
    }
  }

  private func handleSelectAttentionItemOnMain(convId: String) {
    collapseAttentionDrawerOnMain()
    let removed = humanAttentionItems.first(where: { $0.convId == convId })
    humanAttentionItems.removeAll { $0.convId == convId }
    let scrollHint = removed?.scrollHint
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let opened = SessionManager.openSession(convId: convId, scrollHint: scrollHint)
      if !opened, let restore = removed {
        DispatchQueue.main.async { [weak self] in
          guard let self = self, !self.dismissedAttentionIds.contains(convId) else { return }
          if !self.humanAttentionItems.contains(where: { $0.convId == convId }) {
            self.humanAttentionItems.insert(restore, at: 0)
            if self.isEnabled {
              self.ensureRenderLoopOnMain()
            }
          }
        }
      }
    }
  }

  private func handleDismissAttentionItemOnMain(convId: String) {
    dismissedAttentionIds.insert(convId)
    humanAttentionItems.removeAll { $0.convId == convId }
    if humanAttentionItems.isEmpty {
      collapseAttentionDrawerOnMain()
    } else {
      refreshAttentionDrawerContentsOnMain()
      capsuleView?.setAttentionMode(items: humanAttentionItems, expanded: isAttentionDrawerExpanded)
    }
  }

  private func installClickOutsideMonitorOnMain() {
    removeClickOutsideMonitorOnMain()
    let handler: (NSEvent) -> Void = { [weak self] _ in
      guard let self = self, self.isAttentionDrawerExpanded else { return }
      let mouseLoc = NSEvent.mouseLocation
      if let cp = self.capsulePanel, cp.isVisible, cp.frame.contains(mouseLoc) { return }
      if let dp = self.drawerPanel, dp.isVisible, dp.frame.contains(mouseLoc) { return }
      self.collapseAttentionDrawerOnMain()
    }
    globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: handler)
    localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
      handler(event)
      return event
    }
  }

  private func removeClickOutsideMonitorOnMain() {
    if let mon = globalClickMonitor {
      NSEvent.removeMonitor(mon)
      globalClickMonitor = nil
    }
    if let mon = localClickMonitor {
      NSEvent.removeMonitor(mon)
      localClickMonitor = nil
    }
  }

  private func computeCapsuleFrame(width: CGFloat) -> NSRect {
    let h = TakeoverCapsuleView.notchHeight
    var x = round(currentTargetFrame.midX - width * 0.5)
    var y = round(currentTargetFrame.maxY - h)

    let isFullscreen = targetCornerRadiusPt(for: currentTargetFrame) == 0.0
    let center = NSPoint(x: currentTargetFrame.midX, y: currentTargetFrame.midY)
    if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
      let vf = screen.visibleFrame
      let maxY = (isFullscreen ? screen.frame.maxY : vf.maxY) - h
      if y > maxY { y = maxY }
      if y < vf.minY + 4.0 { y = vf.minY + 4.0 }
      let minX = vf.minX + 8.0
      let maxX = vf.maxX - width - 8.0
      if maxX >= minX {
        x = min(max(x, minX), maxX)
      }
    }
    return NSRect(x: x, y: y, width: width, height: h)
  }

  private func updateAttentionDrawerFrameOnMain(capsulePanel cp: TakeoverOverlayPanel, needsReorder: Bool) {
    guard isAttentionDrawerExpanded, !humanAttentionItems.isEmpty else { return }
    let (dp, _) = ensureDrawerPanelOnMain()
    let drawerW = min(312.0, max(240.0, floor(currentTargetFrame.width - 32.0)))
    let drawerH = HumanAttentionDrawerView.preferredHeight(for: humanAttentionItems.count)
    var x = round(cp.frame.midX - drawerW * 0.5)
    var y = round(cp.frame.minY - 4.0 - drawerH)

    let center = NSPoint(x: currentTargetFrame.midX, y: currentTargetFrame.midY)
    if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
      let vf = screen.visibleFrame
      let minX = vf.minX + 8.0
      let maxX = vf.maxX - drawerW - 8.0
      if maxX >= minX {
        x = min(max(x, minX), maxX)
      }
      if y < vf.minY + 8.0 { y = vf.minY + 8.0 }
    }
    let targetRect = NSRect(x: x, y: y, width: drawerW, height: drawerH)
    if dp.frame != targetRect {
      dp.setFrame(targetRect, display: true)
    }
    if !dp.isVisible || needsReorder {
      dp.order(.above, relativeTo: cp.windowNumber)
    }
  }

  private func updateCapsuleOnMain(
    borderPanel: TakeoverOverlayPanel,
    needsReorder: Bool
  ) {
    let (cp, cv) = ensureCapsulePanelOnMain()
    cp.ignoresMouseEvents = true
    cv.setTakeoverMode(statusText: currentStatusText)
    cv.layoutSubtreeIfNeeded()

    let maxW = max(164.0, floor(currentTargetFrame.width - 32.0))
    let w = cv.preferredWidth(maxWidth: maxW)
    let targetRect = computeCapsuleFrame(width: w)
    if cp.frame != targetRect {
      cp.setFrame(targetRect, display: true)
    }
    cp.alphaValue = CGFloat(min(max(masterAlpha, 0.0), 1.0))
    if !cp.isVisible || needsReorder {
      cp.order(.above, relativeTo: borderPanel.windowNumber)
    }
  }

  private func updateAttentionNotchOnMain(needsReorder: Bool) {
    let (cp, cv) = ensureCapsulePanelOnMain()
    cp.ignoresMouseEvents = false
    cv.setAttentionMode(items: humanAttentionItems, expanded: isAttentionDrawerExpanded)
    cv.layoutSubtreeIfNeeded()

    let maxW = min(TakeoverCapsuleView.attentionMaxWidth, max(164.0, floor(currentTargetFrame.width - 32.0)))
    let w = cv.preferredWidth(maxWidth: maxW)
    let targetRect = computeCapsuleFrame(width: w)
    if cp.frame != targetRect {
      cp.setFrame(targetRect, display: true)
    }
    cp.alphaValue = 1.0
    if !cp.isVisible || needsReorder {
      cp.orderFrontRegardless()
    }
    if isAttentionDrawerExpanded {
      updateAttentionDrawerFrameOnMain(capsulePanel: cp, needsReorder: needsReorder)
    }
  }

  private func setRenderTimerIntervalOnMain(_ interval: TimeInterval) {
    if renderTimer != nil && abs(renderTimerInterval - interval) < 0.001 {
      return
    }
    renderTimer?.invalidate()
    renderTimerInterval = interval
    let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
      self?.renderTickOnMain()
    }
    RunLoop.main.add(timer, forMode: .common)
    renderTimer = timer
  }

  private func ensureRenderLoopOnMain() {
    guard isEnabled else { return }
    guard ensurePanelOnMain() != nil else { return }
    if renderTimer == nil {
      lastTickTime = CACurrentMediaTime()
      lastFrameSyncTime = 0
      setRenderTimerIntervalOnMain(1.0 / 60.0)
    }
    renderTickOnMain()
  }

  private func stopRenderAndHide(cancelPendingReveal: Bool = true) {
    if cancelPendingReveal {
      sustainedRevealWorkItem?.cancel()
      sustainedRevealWorkItem = nil
      pendingSustainedReason = ""
      pendingCustomStatusText = nil
    }
    renderTimer?.invalidate()
    renderTimer = nil
    renderTimerInterval = 0
    cachedHasOtherWaiters = false
    masterAlpha = 0
    scrimLevel = 0
    sustainedActive = false
    pulseUntil = 0
    idleGraceUntil = 0
    graceCapUntil = 0
    lastWaiterCheckTime = 0
    currentTargetFrame = .zero
    currentTargetWindowNumber = 0
    lastFrameSyncTime = 0
    attentionRevealCandidateSince = 0
    collapseAttentionDrawerOnMain()
    if isCurrentlyVisible || isAttentionModeVisible {
      isCurrentlyVisible = false
      isAttentionModeVisible = false
      fputs("[\(ts())] [overlay] hidden (idle)\n", stderr)
    }
    capsulePanel?.ignoresMouseEvents = true
    capsulePanel?.orderOut(nil)
    panel?.orderOut(nil)
  }

  // MARK: - Window Frame Lookup (Pure WindowServer, Zero AX IPC)

  private func currentGeminiMainWindowCocoaFrame() -> (frame: NSRect, scale: CGFloat, windowNumber: Int)? {
    let pids = Set(findGeminiPIDs())
    guard !pids.isEmpty else { return nil }
    guard let list = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID
    ) as? [[String: Any]] else {
      return nil
    }
    let selfPid = getpid()
    var bestRect: CGRect?
    var bestWinNum = 0
    var bestArea: CGFloat = 0
    var bestIndex = Int.max
    for (idx, info) in list.enumerated() {
      guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, pids.contains(ownerPid) else {
        continue
      }
      guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
      guard let winNum = info[kCGWindowNumber as String] as? Int, winNum > 0 else { continue }
      guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: boundsDict),
            rect.width >= 360, rect.height >= 280 else {
        continue
      }
      let area = rect.width * rect.height
      if area > bestArea {
        bestArea = area
        bestRect = rect
        bestWinNum = winNum
        bestIndex = idx
      }
    }
    guard let qRect = bestRect, bestWinNum > 0, bestArea > 0 else { return nil }
    // Do not float over another app's opaque window that is actively covering Gemini.
    for idx in 0..<bestIndex {
      let info = list[idx]
      guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32,
            ownerPid != selfPid, !pids.contains(ownerPid) else {
        continue
      }
      guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
      if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
      guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
            let otherRect = CGRect(dictionaryRepresentation: boundsDict) else {
        continue
      }
      if let ownerName = info[kCGWindowOwnerName as String] as? String {
        if ownerName == "WindowManager" {
          // In Stage Manager, WindowManager places an identically-sized layer-0 frame over parked strip thumbnails.
          if abs(otherRect.minX - qRect.minX) <= 4 && abs(otherRect.minY - qRect.minY) <= 4
            && abs(otherRect.width - qRect.width) <= 4 && abs(otherRect.height - qRect.height) <= 4 {
            return nil
          }
          continue
        }
        if ownerName == "Dock" || ownerName == "SystemUIServer" {
          continue
        }
      }
      let inter = qRect.intersection(otherRect)
      if !inter.isNull && (inter.width * inter.height) / bestArea > 0.35 {
        return nil
      }
    }
    let screens = NSScreen.screens
    guard let primaryHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? screens.first?.frame.height else {
      return nil
    }
    let cocoaRect = NSRect(
      x: qRect.minX,
      y: primaryHeight - qRect.maxY,
      width: qRect.width,
      height: qRect.height
    )
    let center = NSPoint(x: cocoaRect.midX, y: cocoaRect.midY)
    let scale = screens.first(where: { $0.frame.contains(center) })?.backingScaleFactor
      ?? NSScreen.main?.backingScaleFactor
      ?? 2.0
    return (cocoaRect, scale, bestWinNum)
  }

  // MARK: - 60fps Metal Frame Render

  private func targetCornerRadiusPt(for frame: NSRect) -> CGFloat {
    let center = NSPoint(x: frame.midX, y: frame.midY)
    if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
      // Native fullscreen windows lose rounded corners on macOS.
      if abs(frame.width - screen.frame.width) <= 2.0 && abs(frame.height - screen.frame.height) <= 2.0 {
        return 0.0
      }
    }
    if #available(macOS 26.0, *) {
      return 26.0
    }
    return 12.0
  }

  private func renderTickOnMain() {
    guard isEnabled else {
      stopRenderAndHide()
      return
    }
    let now = CACurrentMediaTime()
    let dt = Float(min(max(now - lastTickTime, 0.001), 0.1))
    lastTickTime = now

    // Safety poll for cross-process lock release in case a CLI subprocess exited unexpectedly.
    if sustainedActive && (now - lastLockPollTime) >= 0.35 {
      lastLockPollTime = now
      if !UiAutomationLock.shared.isLocallyHeld && !UiAutomationLock.shared.isBusy() {
        sustainedActive = false
        idleGraceUntil = max(idleGraceUntil, now + 0.20)
        graceCapUntil = max(graceCapUntil, now + 1.0)
      }
    }

    // If another task is waiting in the FIFO queue right after a release, keep the overlay
    // steady (up to graceCapUntil) until the next holder acquires and swaps the notch title.
    // Check queue waiters asynchronously on a utility queue so the main RunLoop never blocks on disk I/O.
    if !sustainedActive && now >= idleGraceUntil && now < graceCapUntil && masterAlpha >= 0.08 {
      if cachedHasOtherWaiters {
        idleGraceUntil = min(graceCapUntil, now + 0.22)
      }
      if (now - lastWaiterCheckTime) >= 0.10 && !waiterCheckInFlight {
        lastWaiterCheckTime = now
        waiterCheckInFlight = true
        waiterCheckQueue.async { [weak self] in
          let hasWaiters = UiAutomationLock.shared.hasOtherWaiters()
          DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.waiterCheckInFlight = false
            self.cachedHasOtherWaiters = hasWaiters
            if hasWaiters {
              let t = CACurrentMediaTime()
              if !self.sustainedActive && t < self.graceCapUntil {
                self.idleGraceUntil = min(self.graceCapUntil, t + 0.22)
              }
            } else {
              self.graceCapUntil = 0
            }
          }
        }
      }
    }

    let inGrace = now < idleGraceUntil
    let wantsActive = sustainedActive || inGrace || (now < pulseUntil)
    let hasAttention = !humanAttentionItems.isEmpty
    if wantsActive {
      masterAlpha = min(1.0, masterAlpha + dt / 0.14)
    } else {
      masterAlpha = max(0.0, masterAlpha - dt / 0.45)
    }

    let targetScrim: Float = (sustainedActive || inGrace) ? 0.45 : 0.0
    if scrimLevel < targetScrim {
      scrimLevel = min(targetScrim, scrimLevel + dt / 0.35)
    } else {
      scrimLevel = max(targetScrim, scrimLevel - dt / 0.35)
    }

    if !wantsActive && masterAlpha <= 0.002 {
      if hasAttention {
        // Zero GPU render: hide Metal border while keeping the interactive amber top-edge notch docked.
        if isCurrentlyVisible {
          isCurrentlyVisible = false
          panel?.orderOut(nil)
        }
        let syncInterval: CFTimeInterval = isAttentionDrawerExpanded ? 0.04 : 0.10
        setRenderTimerIntervalOnMain(syncInterval)
        var needsReorder = false
        if (now - lastFrameSyncTime) >= syncInterval {
          lastFrameSyncTime = now
          if let found = currentGeminiMainWindowCocoaFrame() {
            if currentTargetFrame != found.frame {
              currentTargetFrame = found.frame
            }
            if currentTargetWindowNumber != found.windowNumber {
              currentTargetWindowNumber = found.windowNumber
              needsReorder = true
            }
          } else {
            currentTargetFrame = .zero
            currentTargetWindowNumber = 0
            attentionRevealCandidateSince = 0
            if isAttentionModeVisible || isAttentionDrawerExpanded {
              collapseAttentionDrawerOnMain()
              capsulePanel?.orderOut(nil)
              isAttentionModeVisible = false
            }
            return
          }
        }
        guard currentTargetFrame.width > 120, currentTargetFrame.height > 120, currentTargetWindowNumber > 0 else {
          attentionRevealCandidateSince = 0
          if isAttentionModeVisible || isAttentionDrawerExpanded {
            collapseAttentionDrawerOnMain()
            capsulePanel?.orderOut(nil)
            isAttentionModeVisible = false
          }
          return
        }
        if !isAttentionModeVisible {
          // Hysteresis on reveal (hiding stays immediate) so transient window/menu/Stage Manager
          // frames never cause visible flickering.
          if attentionRevealCandidateSince == 0 {
            attentionRevealCandidateSince = now
            return
          }
          if (now - attentionRevealCandidateSince) < Self.attentionRevealDebounce {
            return
          }
          isAttentionModeVisible = true
          needsReorder = true
        }
        updateAttentionNotchOnMain(needsReorder: needsReorder)
        return
      }
      stopRenderAndHide(cancelPendingReveal: false)
      return
    }

    // Takeover animation active: restore 60fps timer and collapse drawer so it never overlaps takeover.
    setRenderTimerIntervalOnMain(1.0 / 60.0)
    attentionRevealCandidateSince = 0
    if isAttentionModeVisible || isAttentionDrawerExpanded {
      isAttentionModeVisible = false
      collapseAttentionDrawerOnMain()
    }

    guard let (p, view) = ensurePanelOnMain() else {
      stopRenderAndHide()
      return
    }

    // Refresh Gemini window bounds & windowNumber at ~30Hz via zero-IPC CGWindowList.
    var backingScale: CGFloat = p.backingScaleFactor
    var needsReorder = false
    if (now - lastFrameSyncTime) >= 0.032 {
      lastFrameSyncTime = now
      if let found = currentGeminiMainWindowCocoaFrame() {
        backingScale = found.scale
        if currentTargetFrame != found.frame {
          currentTargetFrame = found.frame
          p.setFrame(found.frame, display: false)
        }
        if currentTargetWindowNumber != found.windowNumber {
          currentTargetWindowNumber = found.windowNumber
          needsReorder = true
        }
      } else {
        currentTargetFrame = .zero
        currentTargetWindowNumber = 0
        if isCurrentlyVisible {
          isCurrentlyVisible = false
          fputs("[\(ts())] [overlay] hidden (no on-screen Gemini window)\n", stderr)
        }
        capsulePanel?.orderOut(nil)
        p.orderOut(nil)
        return
      }
    }

    guard currentTargetFrame.width > 120, currentTargetFrame.height > 120, currentTargetWindowNumber > 0 else {
      if isCurrentlyVisible {
        isCurrentlyVisible = false
      }
      capsulePanel?.orderOut(nil)
      p.orderOut(nil)
      return
    }

    if !p.isVisible || needsReorder {
      p.orderFrontRegardless()
    }
    if !isCurrentlyVisible {
      isCurrentlyVisible = true
      fputs("[\(ts())] [overlay] visible frame=\(NSStringFromRect(currentTargetFrame)) win=\(currentTargetWindowNumber) scale=\(backingScale) sustained=\(sustainedActive)\n", stderr)
    }

    let scale = Float(max(backingScale, 1.0))
    let wPx = Float(currentTargetFrame.width) * scale
    let hPx = Float(currentTargetFrame.height) * scale
    let cornerRadiusPt = targetCornerRadiusPt(for: currentTargetFrame)
    let cornerRadiusPx = Float(cornerRadiusPt) * scale
    view.updateDrawableSize(boundsSize: currentTargetFrame.size, scale: backingScale, cornerRadius: cornerRadiusPt)

    let elapsed = Float(now - animationStart)
    let sweepElapsed = Float(now - sweepStart)
    let sweepDuration: Float = 0.95
    let sweepPlaying = sweepElapsed >= 0 && sweepElapsed < sweepDuration

    let diag = hypot(wPx, hPx)
    let sweepProgress = min(max(sweepElapsed / sweepDuration, 0.0), 1.0)
    // Cubic ease-out expansion for the ego-style rising wavefront.
    let easedProgress = 1.0 - pow(1.0 - sweepProgress, 3.0)
    let sweepRadius = easedProgress * (diag * 1.15)
    let sweepOpacity: Float = sweepPlaying
      ? (1.0 - pow(sweepProgress, 2.0)) * 0.95
      : 0.0
    let rimBoost: Float = sweepPlaying
      ? (1.25 + 0.65 * (1.0 - sweepProgress))
      : 1.2

    let uniforms = TakeoverShaderUniforms(
      resolution: SIMD2<Float>(wPx, hPx),
      outerStroke: 10.0 * scale,
      outerBlur: 20.0 * scale,
      outerRadius: cornerRadiusPx,
      outerFade: 1.0,
      outerScrollOffset: elapsed * 180.0 * scale,
      innerStroke: 5.5 * scale,
      innerBlur: 10.0 * scale,
      innerRadius: cornerRadiusPx,
      innerFade: 1.0,
      innerScrollOffset: -elapsed * 210.0 * scale,
      outerAccent: SIMD4<Float>(0.14, 0.52, 1.0, 1.0),
      innerAccent: SIMD4<Float>(0.38, 0.88, 1.0, 1.0),
      sweepA: SIMD4<Float>(wPx * 0.5, -24.0 * scale, sweepRadius, sweepOpacity),
      sweepB: SIMD4<Float>(42.0 * scale, 185.0 * scale, 22.0 * scale, sweepElapsed),
      sweepColorA: SIMD4<Float>(0.14, 0.52, 1.0, 1.0),
      sweepColorB: SIMD4<Float>(0.24, 0.92, 1.0, 1.0),
      sweepColorC: SIMD4<Float>(0.60, 0.36, 1.0, 1.0),
      sweepD: SIMD4<Float>(0.55, wPx * 0.16, 1.0 / scale, sweepPlaying ? 1.0 : 0.0),
      rimBoost: rimBoost,
      scrim: scrimLevel,
      masterAlpha: masterAlpha,
      time: elapsed
    )

    view.render(uniforms: uniforms)
    updateCapsuleOnMain(borderPanel: p, needsReorder: needsReorder)
  }
}
