import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:pasteboard/pasteboard.dart';
import 'campaign_message.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'admin_service.dart';

/// Admin-only campaign composer. Email delivery is intentionally not offered
/// without a verified provider, suppression list and unsubscribe endpoint.
class MarketingStudio extends StatefulWidget {
  const MarketingStudio({super.key, required this.clients, this.fixedRecipient, this.selectAll = false});
  final String? fixedRecipient;
  final bool selectAll;
  final List<AdminClient> clients;
  @override State<MarketingStudio> createState() => _MarketingStudioState();
}

class _MarketingStudioState extends State<MarketingStudio> {
  final search = TextEditingController();
  final subject = TextEditingController(text: 'A little inspiration from PageClock');
  final editor = TextEditingController();
  final selected = <String>{};
  bool all = false, sending = false;
  String channel = 'Inbox';
  String template = 'Focus challenge';
  String? feedback, attachment, lastPayload, requestId;
  bool _feedbackIsError = false;

  void _setFeedback(String? message, {bool isError = false}) {
    feedback = message;
    _feedbackIsError = isError;
  }

  Future<void> attach(bool fromClipboard) async {
    try {
      final bytes = fromClipboard ? await Pasteboard.image :
        (await FilePicker.platform.pickFiles(type: FileType.custom,
          allowedExtensions: ['png','jpg','jpeg'], withData: true))?.files.single.bytes;
      if (!mounted) return;
      if (bytes == null) {
        if (fromClipboard) setState(() => _setFeedback('Copy a PNG or JPEG image, or choose an image file.', isError: true));
        return;
      }
      if (bytes.length > 512 * 1024) throw const FormatException();
      final encoded = base64Encode(bytes);
      if (!encoded.startsWith('iVBORw0KGgo') && !encoded.startsWith('/9j/')) throw const FormatException();
      setState(() {attachment = encoded; _setFeedback(null);});
    } catch (_) {
      if (mounted) setState(() => _setFeedback('Choose a PNG or JPEG up to 512 KB.', isError: true));
    }
  }

  static const templates = <String,String>{
    'Focus challenge': '<h1>Ready for your next focus session?</h1><p>Set aside 25 minutes for what matters today.</p><p>Open PageClock and start your focus timer.</p>',
    'Product update': '<h1>What\'s new in PageClock</h1><p>We have been improving your reading experience.</p><p>Explore the latest updates inside PageClock.</p>',
    'Welcome': '<h1>Welcome to PageClock!</h1><p>Build your reading rhythm, one session at a time.</p>',
    'Custom HTML': '<h1>Your headline</h1><p>Write your announcement here.</p>',
  };

  @override void initState() { super.initState(); editor.text = templates[template]!; all = widget.selectAll; if (widget.fixedRecipient != null) selected.add(widget.fixedRecipient!); }
  @override void dispose() { search.dispose(); subject.dispose(); editor.dispose(); super.dispose(); }

  String get plainText => campaignText(editor.text).toPlainText().trim();

  Future<void> sendInbox() async {
    if (sending || channel != 'Inbox') return;
    final title=subject.text.trim(), body=plainText, source=editor.text, image=attachment;
    if (title.isEmpty || (body.isEmpty && image == null) || title.length>120 || body.length>1800) {
      setState(() => _setFeedback('Enter a subject (up to 120 characters) and message (up to 1800 characters).', isError: true));
      return;
    }
    final targets=all?widget.clients.map((c)=>c.id).toList():selected.toList();
    if (targets.isEmpty) {setState(() => _setFeedback('Choose at least one recipient.', isError: true));return;}
    final confirmed=await showDialog<bool>(context:context,builder:(dialog)=>AlertDialog(
      title:const Text('Confirm campaign delivery'),
      content:Text('Send this inbox announcement to ${targets.length} selected client(s)? This action cannot be undone.'),
      actions:[TextButton(onPressed:()=>Navigator.pop(dialog,false),child:const Text('Cancel')),
        FilledButton(onPressed:()=>Navigator.pop(dialog,true),child:const Text('Send'))]));
    if (confirmed!=true || !mounted)return;
    setState(()=>sending=true);
    try {
      targets.sort();
      final payload = jsonEncode([targets,title,source,image]);
      if (lastPayload != payload) {
        requestId = const Uuid().v4();
        lastPayload = payload;
      }
      final count = await Supabase.instance.client.rpc('send_campaign', params: {
        'request_id':requestId, 'recipients':targets, 'title':title, 'html':source,
        'fallback':'$title\n\n$body'.trim(), 'image_data':image,
      });
      if (mounted) setState(() => _setFeedback('Delivered to $count client inboxes.'));
    } catch (_) {
      if (mounted) setState(() => _setFeedback('Delivery unconfirmed. Check recipient access and retry.', isError: true));
    } finally {if(mounted)setState(()=>sending=false);}
  }

  @override Widget build(BuildContext context) {
    final visible=widget.clients.where((c)=>'${c.name} ${c.email}'.toLowerCase().contains(search.text.toLowerCase())).toList();
    final theme=Theme.of(context);
    final cs=theme.colorScheme;
    final fixedClient = widget.fixedRecipient == null
        ? null
        : (widget.clients.where((c) => c.id == widget.fixedRecipient).firstOrNull ??
            widget.clients.firstOrNull);
    return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Text('Create announcements, select your audience, and review content before sending.',
        style: TextStyle(color: cs.onSurfaceVariant)),
      const SizedBox(height:16),
      SegmentedButton<String>(segments:const [
        ButtonSegment(value:'Inbox',label:Text('In-app campaign'),icon:Icon(Icons.notifications_outlined)),
        ButtonSegment(value:'Email',label:Text('Email drafts'),icon:Icon(Icons.mail_outline)),
      ],selected:{channel},onSelectionChanged:(values)=>setState(()=>channel=values.first)),
      const SizedBox(height:16),
      if(channel=='Email') ...[
        Card.outlined(child:Padding(padding:const EdgeInsets.all(16),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          const Text('Email delivery not configured',style:TextStyle(fontWeight:FontWeight.bold)),
          const SizedBox(height:6),
          const Text('Prepare HTML and copy it for review. Sending is disabled until a verified sender domain, provider, consent records and unsubscribe handling are configured.'),
          const SizedBox(height:10),
          OutlinedButton.icon(onPressed:()=>Clipboard.setData(ClipboardData(text:editor.text)),icon:const Icon(Icons.copy),label:const Text('Copy HTML draft')),
        ]))),
        const SizedBox(height:16),
      ],
      Card.outlined(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Composer', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(value:template,decoration:const InputDecoration(labelText:'Template',border:OutlineInputBorder()),
                items:templates.keys.map((name)=>DropdownMenuItem(value:name,child:Text(name))).toList(),
                onChanged:(value){if(value!=null)setState((){template=value;editor.text=templates[value]!;});}),
              const SizedBox(height:12),
              TextField(controller:subject,onChanged:(_)=>setState((){}),maxLength:120,decoration:const InputDecoration(labelText:'Subject / notification title',border:OutlineInputBorder())),
              const SizedBox(height:12),
              TextField(controller:editor,minLines:6,maxLines:12,maxLength:12000,
                onChanged:(_)=>setState((){}),decoration:const InputDecoration(labelText:'HTML source',alignLabelWithHint:true,border:OutlineInputBorder())),
              const SizedBox(height:12),
              Wrap(spacing: 8, runSpacing: 8, children: [
                OutlinedButton(onPressed: () => attach(true), child: const Text('Paste image')),
                OutlinedButton(onPressed: () => attach(false), child: const Text('Choose image')),
                if (attachment != null) TextButton(onPressed: () => setState(() => attachment=null), child: const Text('Remove image')),
              ]),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      Card.outlined(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Inbox preview', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 12),
              CampaignMessage(title:subject.text,source:editor.text,image:attachment),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      Card.outlined(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Audience', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              if (widget.fixedRecipient != null)
                Text(fixedClient?.name ?? 'Recipient unavailable')
              else
                CheckboxListTile(contentPadding: EdgeInsets.zero, value:all,onChanged:(v)=>setState(()=>all=v??false),title:const Text('All registered clients'),subtitle:Text('${widget.clients.length} accounts')),
              if(!all && widget.fixedRecipient == null) ...[
                const SizedBox(height: 8),
                TextField(controller:search,onChanged:(_)=>setState((){}),decoration:const InputDecoration(prefixIcon:Icon(Icons.search),labelText:'Search clients by name or email',border:OutlineInputBorder())),
                const SizedBox(height:8),
                SizedBox(
                  height:240,
                  child: visible.isEmpty
                      ? Center(
                          child: Text(
                            'No clients match your search.',
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                        )
                      : ListView.builder(itemCount:visible.length,itemBuilder:(context,i){
                          final c=visible[i];
                          return CheckboxListTile(dense:true,value:selected.contains(c.id),title:Text(c.name),subtitle:Text(c.email),
                            onChanged:(v)=>setState((){if(v==true){selected.add(c.id);}else{selected.remove(c.id);}}));
                        }),
                ),
              ],
            ],
          ),
        ),
      ),
      if(feedback!=null) ...[
        const SizedBox(height: 16),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: _feedbackIsError ? cs.errorContainer : cs.primaryContainer,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: (_feedbackIsError ? cs.error : cs.primary).withValues(alpha: 0.35),
            ),
          ),
          child: Row(
            children: [
              Icon(
                _feedbackIsError ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
                size: 18,
                color: _feedbackIsError ? cs.onErrorContainer : cs.onPrimaryContainer,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  feedback!,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: _feedbackIsError ? cs.onErrorContainer : cs.onPrimaryContainer,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
      const SizedBox(height: 16),
      if(channel=='Inbox') FilledButton.icon(onPressed:sending?null:sendInbox,
        icon:const Icon(Icons.send),label:Text(sending?'Sending…':'Review and send to ${all?widget.clients.length:selected.length} clients')),
    ]);
  }
}
