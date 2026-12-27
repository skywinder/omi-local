import 'package:flutter/material.dart';
import 'package:omi/ui/format/omi_duration.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'accents.dart';

class RecordingPlayerBar extends StatefulWidget {
  const RecordingPlayerBar({
    super.key,
    required this.duration,
    required this.position,
    required this.playing,
    required this.onToggle,
    required this.onSeek,
    required this.speed,
    required this.onSpeed,
  });

  final Duration duration;
  final Duration position;
  final bool playing;
  final double speed;
  final ValueChanged<double>? onSpeed;
  final VoidCallback? onToggle;
  final ValueChanged<Duration>? onSeek;

  @override
  State<RecordingPlayerBar> createState() => _RecordingPlayerBarState();
}

class _RecordingPlayerBarState extends State<RecordingPlayerBar> {
  double? dragging;

  @override
  Widget build(BuildContext context) {
    final length = widget.duration.inMilliseconds.toDouble();
    final position = (dragging ?? widget.position.inMilliseconds.toDouble()).clamp(0.0, length > 0 ? length : 0.0);
    final canSeek = length > 0 && widget.onSeek != null;
    String clock(double milliseconds) => OmiDuration.offset(milliseconds ~/ 1000);
    final accent = NextAccent.teal.of(context);
    final clockText = Text(
      '${clock(position)} / ${clock(length)}',
      style: Theme.of(context).textTheme.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
    );
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
        trackHeight: 4,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          LayoutBuilder(
            builder: (context, box) {
              final slider = Slider(
                activeColor: NextAccent.teal.of(context),
                value: position,
                max: length > 0 ? length : 1,
                semanticFormatterCallback: clock,
                onChanged: canSeek ? (value) => setState(() => dragging = value) : null,
                onChangeEnd: canSeek
                    ? (value) {
                        setState(() => dragging = null);
                        widget.onSeek!(Duration(milliseconds: value.round()));
                      }
                    : null,
              );
              if (box.maxWidth < MediaQuery.textScalerOf(context).scale(226)) {
                return Column(children: [slider, clockText]);
              }
              return Row(
                children: [
                  Expanded(child: slider),
                  const SizedBox(width: 4),
                  clockText,
                ],
              );
            },
          ),
          Wrap(
            spacing: 6,
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: context.l10n.skipBack10Seconds,
                icon: const Icon(Icons.replay_10_rounded),
                onPressed: canSeek && position > 0
                    ? () => widget.onSeek!(Duration(milliseconds: (position - 10000).clamp(0.0, length).round()))
                    : null,
              ),
              Material(
                shape: const CircleBorder(),
                color: widget.onToggle == null ? Theme.of(context).disabledColor : accent,
                child: IconButton(
                  iconSize: 28,
                  color: Theme.of(context).colorScheme.onPrimary,
                  tooltip: widget.playing ? context.l10n.pause : context.l10n.play,
                  icon: Icon(widget.playing ? Icons.pause : Icons.play_arrow),
                  onPressed: widget.onToggle,
                ),
              ),
              IconButton(
                tooltip: context.l10n.skipForward10Seconds,
                icon: const Icon(Icons.forward_10_rounded),
                onPressed: canSeek && position < length
                    ? () => widget.onSeek!(Duration(milliseconds: (position + 10000).clamp(0.0, length).round()))
                    : null,
              ),
              PopupMenuButton<double>(
                enabled: widget.onSpeed != null,
                initialValue: widget.speed,
                onSelected: widget.onSpeed,
                itemBuilder: (_) => [
                  for (final rate in const [0.75, 1.0, 1.25, 1.5, 2.0])
                    CheckedPopupMenuItem(value: rate, checked: rate == widget.speed, child: Text('$rate×')),
                ],
                child: ConstrainedBox(
                  key: const ValueKey('recording-speed'),
                  constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
                  child: Center(
                    widthFactor: 1,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: NextAccent.teal.tint(context),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(10, 7, 6, 7),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '${widget.speed}×',
                              style: Theme.of(context).textTheme.labelLarge?.copyWith(color: accent),
                            ),
                            Icon(Icons.expand_more, size: 18, color: accent),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
