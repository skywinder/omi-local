import 'package:flutter/material.dart';
import 'package:omi/ui/omi_tokens.dart';

/// Shared surface for content and related controls in the paired client.
class NextPanel extends StatelessWidget {
  const NextPanel({super.key, required this.child, this.padding = EdgeInsets.zero});

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Material(
    color: OmiColors.surface1,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
      side: BorderSide(color: OmiColors.textPrimary.withValues(alpha: .08)),
    ),
    clipBehavior: Clip.antiAlias,
    child: Padding(padding: padding, child: child),
  );
}

/// Reserve room for the scrollable content even with large type, landscape
/// orientation, or several simultaneous capture notices.
class NextPanelLayout extends StatelessWidget {
  const NextPanelLayout({super.key, required this.controls, this.tabs, required this.body});

  final List<Widget> controls;
  final Widget? tabs;
  final Widget body;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: LayoutBuilder(
      builder: (context, viewport) => Column(
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: viewport.maxHeight * (tabs == null ? .65 : .58)),
            child: SingleChildScrollView(
              primary: false,
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: controls),
            ),
          ),
          if (tabs != null) tabs!,
          Expanded(child: body),
        ],
      ),
    ),
  );
}
