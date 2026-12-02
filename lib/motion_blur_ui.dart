// =============================================================================
// AEReality / Shaderly - Motion Blur settings UI (NeuFlow rewrite)
//
// The two panels at the top of the Motion S screen: QUICK PRESETS + FLOW (quality tier, engine) and MOTION BLUR (the seven creative controls). Every key
// control has a "!" badge; tapping it opens a short plain-English explanation (no jargon).
//
// Built for a light UI: every slider keeps its own drag state, so moving a slider repaints ONE small widget; the screen above is not rebuilt. Only the preset
// row listens to a ValueNotifier (it highlights the preset the sliders currently match). Same look as SmoothSliderRow (shelf plate, diamond dot, accent value
// pill), without its slide-in entrance animation.
// =============================================================================

import 'package:flutter/material.dart';

import 'accent_state.dart';
import 'constants.dart';
import 'motion_blur_params.dart';
import 'ui_kit.dart';

/// The plain-English texts of the "!" badges (one place, so the wording is easy to change).
class MotionBlurHelp {
  MotionBlurHelp._();
  static const String flowQuality =
      'Controls how detailed the motion detection is. Lower settings render much faster on your phone with the same sharp video quality, while higher settings keep fast-moving edges cleaner.';
  static const String blurAmount =
      'Controls how long the motion streaks are. 180\u00B0 looks like a real movie camera; 360\u00B0+ gives that heavy, streaky After Effects and NodeVideo edit look.';
  static const String streakGlow = 'Makes bright lights, reflections, and sharp edges smear into glowing streaks instead of dull gray smudges.';
  static const String alignment =
      'Controls where the blur sits. Center (0.0) blurs evenly in both directions; negative values leave a trail behind the movement.';
  static const String smoothness = 'Higher values make fast streaks silky smooth instead of choppy, at the cost of slightly slower export times.';
  static const String antiJello = 'Stops backgrounds from bending or rippling like jelly around fast-moving people or objects.';
  static const String staticLock = 'Ignores tiny camera shake or film grain so still backgrounds stay 100% razor-sharp.';
  static const String maxStreak = 'Prevents ultra-fast glitches or whip-pans from smearing the entire screen.';
  static const String engine =
      'CPU is the safe choice. The phone accelerator (NNAPI) can be faster on some phones, but it is experimental: if the app misbehaves, switch back to CPU.';
}

/// Round "!" button. Tap = a small popover with [text]; it closes by itself after a few seconds or on the next tap.
class InfoBadge extends StatelessWidget {
  final String text;
  const InfoBadge({super.key, required this.text});

  @override
  Widget build(BuildContext context) {
    final accent = gCustomAccentColor.value;
    return Tooltip(
      message: text,
      triggerMode: TooltipTriggerMode.tap,
      showDuration: const Duration(seconds: 8),
      waitDuration: Duration.zero,
      preferBelow: true,
      margin: const EdgeInsets.symmetric(horizontal: 18),
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 12),
      textStyle: const TextStyle(color: Colors.white, fontSize: 12.5, height: 1.35, fontWeight: FontWeight.w500),
      decoration: ShapeDecoration(
        color: kCardDark,
        shape: shelfShape(cut: 7, edge: accent.withOpacity(0.55)),
        shadows: [BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 14, offset: const Offset(0, 5))],
      ),
      child: SizedBox(
        width: 30,
        height: 28,
        child: Center(
          child: Container(
            width: 17,
            height: 17,
            alignment: Alignment.center,
            decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: accent.withOpacity(0.8), width: 1.2)),
            child: Text('!', style: TextStyle(color: accent, fontSize: 11, height: 1.0, fontWeight: FontWeight.w900)),
          ),
        ),
      ),
    );
  }
}

/// Slider row in the app's shelf style with an optional "!" badge. [format] turns the value into the text of the pill (degrees, percent ...).
class NfSlider extends StatefulWidget {
  final String title;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final String Function(double) format;
  final ValueChanged<double> onChanged;
  final VoidCallback? onEnded;
  final String? info;

  const NfSlider({
    super.key,
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.format,
    required this.onChanged,
    this.onEnded,
    this.divisions,
    this.info,
  });

  @override
  State<NfSlider> createState() => _NfSliderState();
}

class _NfSliderState extends State<NfSlider> {
  late double _v;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _v = widget.value;
  }

  @override
  void didUpdateWidget(covariant NfSlider old) {
    super.didUpdateWidget(old);
    if (!_dragging) _v = widget.value; // a preset changed the value from outside
  }

  @override
  Widget build(BuildContext context) {
    final accent = gCustomAccentColor.value;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4.0, horizontal: 4.0),
      child: DecoratedBox(
        decoration: ShapeDecoration(color: gPalette.value.control, shape: shelfShape(cut: 7, edge: Colors.white.withOpacity(0.05))),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 10, 3),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  DiamondDot(size: 5, color: accent.withOpacity(0.8)),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
                  ),
                  if (widget.info != null) InfoBadge(text: widget.info!),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: ShapeDecoration(color: accent.withOpacity(0.12), shape: shelfShape(cut: 4, edge: accent.withOpacity(0.35))),
                    child: Text(widget.format(_v), style: TextStyle(color: accent, fontSize: 11, fontFamily: 'monospace', fontWeight: FontWeight.bold)),
                  ),
                ],
              ),
              SliderTheme(
                data: shelfSliderTheme(context),
                child: Slider(
                  value: _v.clamp(widget.min, widget.max).toDouble(),
                  min: widget.min,
                  max: widget.max,
                  divisions: widget.divisions,
                  onChangeStart: (_) => _dragging = true,
                  onChanged: (x) {
                    setState(() => _v = x); // only this row repaints
                    widget.onChanged(x);
                  },
                  onChangeEnd: (_) {
                    _dragging = false;
                    widget.onEnded?.call();
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Row of chips (one selected), same look as the screen's other chip rows. [info] adds the "!" badge next to the title.
class NfChips extends StatelessWidget {
  final String title;
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onPick;
  final String? info;
  const NfChips({super.key, required this.title, required this.labels, required this.selected, required this.onPick, this.info});

  @override
  Widget build(BuildContext context) {
    final accent = gCustomAccentColor.value;
    final cols = accentColors();
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text(title, style: const TextStyle(color: Colors.white54, fontSize: 11, fontWeight: FontWeight.w600)),
            if (info != null) InfoBadge(text: info!),
          ]),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (int i = 0; i < labels.length; i++)
                GestureDetector(
                  onTap: () => onPick(i),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: ShapeDecoration(
                      gradient: i == selected ? LinearGradient(colors: cols) : null,
                      shape: shelfShape(cut: 6, edge: i == selected ? Colors.white.withOpacity(0.35) : accent.withOpacity(0.28)),
                    ),
                    child: Text(labels[i], style: TextStyle(color: i == selected ? Colors.black : accent, fontWeight: FontWeight.w800, fontSize: 11.5)),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The QUICK PRESETS + FLOW + MOTION BLUR panels. [settings] is edited IN PLACE; [onChanged] tells the screen to refresh the preview (called on every slider move,
/// the screen debounces). [onFlowChanged] is called when the flow quality / engine changed (the cached flow of the preview is then stale).
class MotionBlurPanels extends StatefulWidget {
  final MotionBlurSettings settings;
  final int accel; // 0 = CPU, 1 = NNAPI
  final ValueChanged<int> onAccelChanged;
  final VoidCallback onChanged;
  final VoidCallback onFlowChanged;
  final int flowInputSize; // what the loaded model really runs at (0 = not known yet)
  const MotionBlurPanels({
    super.key,
    required this.settings,
    required this.accel,
    required this.onAccelChanged,
    required this.onChanged,
    required this.onFlowChanged,
    this.flowInputSize = 0,
  });

  @override
  State<MotionBlurPanels> createState() => _MotionBlurPanelsState();
}

class _MotionBlurPanelsState extends State<MotionBlurPanels> {
  late final ValueNotifier<int> _preset = ValueNotifier<int>(MotionBlurPresets.match(widget.settings));
  int _sliderEpoch = 0; // bumped by a preset so every slider re-reads its value

  @override
  void dispose() {
    _preset.dispose();
    super.dispose();
  }

  MotionBlurSettings get s => widget.settings;

  void _touched() {
    _preset.value = MotionBlurPresets.match(s);
    widget.onChanged();
  }

  void _applyPreset(int i) {
    final oldQ = s.qualityPreset;
    MotionBlurPresets.apply(MotionBlurPresets.all[i], s);
    _preset.value = i;
    setState(() => _sliderEpoch++);
    if (oldQ != s.qualityPreset) widget.onFlowChanged();
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final accent = gCustomAccentColor.value;
    final cols = accentColors();
    final k = ValueKey<int>(_sliderEpoch);
    final int runs = widget.flowInputSize;
    final int want = s.proxySize;
    return Column(
      children: [
        // ---- quick presets -------------------------------------------------------------------------------------------------
        ShelfPanel(
          title: 'QUICK PRESETS',
          icon: Icons.bolt_rounded,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ValueListenableBuilder<int>(
                valueListenable: _preset,
                builder: (context, sel, _) => Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (int i = 0; i < MotionBlurPresets.all.length; i++)
                      GestureDetector(
                        onTap: () => _applyPreset(i),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                          decoration: ShapeDecoration(
                            gradient: i == sel ? LinearGradient(colors: cols) : null,
                            shape: shelfShape(cut: 6, edge: i == sel ? Colors.white.withOpacity(0.35) : accent.withOpacity(0.28)),
                          ),
                          child: Text(MotionBlurPresets.all[i].name,
                              style: TextStyle(color: i == sel ? Colors.black : accent, fontWeight: FontWeight.w800, fontSize: 11.5)),
                        ),
                      ),
                  ],
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: _preset,
                builder: (context, sel, _) => Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                  child: Text(sel >= 0 ? MotionBlurPresets.all[sel].hint : 'Custom settings.', style: const TextStyle(color: Colors.white38, fontSize: 11)),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // ---- flow ------------------------------------------------------------------------------------------------------------
        ShelfPanel(
          title: 'OPTICAL FLOW  (NeuFlow v2)',
          icon: Icons.timeline_rounded,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(6, 0, 6, 4),
                child: Text(
                  'An AI model measures how every pixel moves between this frame and the one before it. The blur follows that real motion, like ReelSmart Motion Blur. '
                  'No frames are added or invented, and still parts of the picture are not touched.',
                  style: TextStyle(color: Colors.white38, fontSize: 11),
                ),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                activeColor: accent,
                title: const Text('Motion blur', style: TextStyle(color: Colors.white70, fontSize: 12.5, fontWeight: FontWeight.w600)),
                value: s.enabled,
                onChanged: (v) {
                  setState(() => s.enabled = v);
                  widget.onChanged();
                },
              ),
              NfChips(
                title: 'Flow Quality',
                info: MotionBlurHelp.flowQuality,
                labels: const ['Fast  256', 'Balanced  384', 'Ultra  512'],
                selected: s.qualityPreset,
                onPick: (i) {
                  setState(() => s.qualityPreset = i);
                  _preset.value = MotionBlurPresets.match(s);
                  widget.onFlowChanged();
                  widget.onChanged();
                },
              ),
              if (runs > 0 && runs != want)
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
                  child: Text('Your model file is fixed at $runs x $runs, so it runs at that size whatever the tier says.',
                      style: const TextStyle(color: Colors.orangeAccent, fontSize: 10.5)),
                ),
              NfChips(
                title: 'Engine',
                info: MotionBlurHelp.engine,
                labels: const ['CPU (stable)', 'Phone accelerator (experimental)'],
                selected: widget.accel,
                onPick: (i) {
                  widget.onAccelChanged(i);
                  widget.onFlowChanged();
                  widget.onChanged();
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // ---- the blur --------------------------------------------------------------------------------------------------------
        ShelfPanel(
          title: 'MOTION BLUR',
          icon: Icons.speed_rounded,
          child: Column(children: [
            NfSlider(
              key: ValueKey('amount$k'),
              title: 'Blur Amount (shutter)',
              info: MotionBlurHelp.blurAmount,
              value: s.shutterAngle * 360.0,
              min: 0,
              max: 720,
              format: (v) => '${v.round()}\u00B0',
              onChanged: (v) {
                s.shutterAngle = v / 360.0;
                _touched();
              },
            ),
            NfSlider(
              key: ValueKey('glow$k'),
              title: 'Streak Glow',
              info: MotionBlurHelp.streakGlow,
              value: s.streakIntensity,
              min: 1.0,
              max: 3.0,
              format: (v) => v.toStringAsFixed(2),
              onChanged: (v) {
                s.streakIntensity = v;
                _touched();
              },
            ),
            NfSlider(
              key: ValueKey('phase$k'),
              title: 'Shutter Alignment',
              info: MotionBlurHelp.alignment,
              value: s.shutterPhase,
              min: -0.5,
              max: 0.5,
              format: (v) => v.abs() < 0.005 ? 'center' : v.toStringAsFixed(2),
              onChanged: (v) {
                s.shutterPhase = v;
                _touched();
              },
            ),
            NfSlider(
              key: ValueKey('samples$k'),
              title: 'Smoothness (samples)',
              info: MotionBlurHelp.smoothness,
              value: s.samples.toDouble(),
              min: 8,
              max: 32,
              divisions: 24,
              format: (v) => '${v.round()}',
              onChanged: (v) {
                s.samples = v.round();
                _touched();
              },
            ),
            NfSlider(
              key: ValueKey('snap$k'),
              title: 'Anti-Jello Edge Lock',
              info: MotionBlurHelp.antiJello,
              value: s.edgeSnap,
              min: 0.0,
              max: 1.0,
              format: (v) => '${(v * 100).round()}%',
              onChanged: (v) {
                s.edgeSnap = v;
                _touched();
              },
            ),
            NfSlider(
              key: ValueKey('thr$k'),
              title: 'Static Lock',
              info: MotionBlurHelp.staticLock,
              value: s.motionThreshold,
              min: 0.0,
              max: 0.05,
              format: (v) => v.toStringAsFixed(4),
              onChanged: (v) {
                s.motionThreshold = v;
                _touched();
              },
            ),
            NfSlider(
              key: ValueKey('max$k'),
              title: 'Max Streak Limit',
              info: MotionBlurHelp.maxStreak,
              value: s.maxBlurClamp,
              min: 0.01,
              max: 0.25,
              format: (v) => '${(v * 100).round()}%',
              onChanged: (v) {
                s.maxBlurClamp = v;
                _touched();
              },
            ),
          ]),
        ),
      ],
    );
  }
}
