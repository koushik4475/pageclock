import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;

TextSpan campaignText(String source) {
  TextSpan render(dom.Node node) {
    if (node is dom.Text) return TextSpan(text: node.data);
    final tag = node is dom.Element ? node.localName : '';
    if (const {'script', 'style', 'template', 'iframe', 'object', 'svg', 'head'}.contains(tag)) {
      return const TextSpan();
    }
    if (tag == 'br') return const TextSpan(text: '\n');
    final heading = const {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'}.contains(tag);
    final block = heading || const {'p', 'div', 'li', 'tr', 'blockquote'}.contains(tag);
    return TextSpan(
      style: TextStyle(
        fontSize: heading ? 21 : null,
        fontWeight: heading || tag == 'strong' || tag == 'b' ? FontWeight.bold : null,
        fontStyle: tag == 'i' || tag == 'em' ? FontStyle.italic : null,
      ),
      children: [
        if (tag == 'li') const TextSpan(text: '• '),
        ...node.nodes.map(render),
        if (block) const TextSpan(text: '\n'),
        if (tag == 'td') const TextSpan(text: ' '),
      ],
    );
  }
  return render(html.parseFragment(source));
}

class CampaignMessage extends StatelessWidget {
  const CampaignMessage({super.key, required this.title, required this.source, this.image});
  final String title, source;
  final String? image;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title, style: Theme.of(context).textTheme.titleLarge),
      const SizedBox(height: 8),
      Text.rich(campaignText(source)),
      if (image != null)
        Builder(
          builder: (_) {
            try {
              final bytes = base64Decode(image!);
              return Image.memory(
                bytes,
                height: 200,
                fit: BoxFit.contain,
                cacheWidth: 800,
                errorBuilder: (_, __, ___) => const Text('Image unavailable'),
              );
            } catch (_) {
              return const Text('Image unavailable');
            }
          },
        ),
    ],
  );
}
