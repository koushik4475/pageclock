import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'admin_service.dart';

/// Admin-only campaign composer. Email delivery is intentionally not offered
/// without a verified provider, suppression list and unsubscribe endpoint.
class MarketingStudio extends StatefulWidget {
  const MarketingStudio({super.key, required this.clients});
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
  String? feedback;

  static const templates = <String,String>{
    'Focus challenge': '<h1>Ready for your next focus session?</h1><p>Set aside 25 minutes for what matters today.</p><p>Open PageClock and start your focus timer.</p>',
    'Product update': '<h1>What\'s new in PageClock</h1><p>We have been improving your reading experience.</p><p>Explore the latest updates inside PageClock.</p>',
    'Welcome': '<h1>Welcome to PageClock!</h1><p>Build your reading rhythm, one session at a time.</p>',
    'Custom HTML': '<h1>Your headline</h1><p>Write your announcement here.</p>',
  };

  @override void initState() { super.initState(); editor.text = templates[template]!; }
  @override void dispose() { search.dispose(); subject.dispose(); editor.dispose(); super.dispose(); }

  String get plainText => editor.text
    .replaceAll(RegExp(r'<(script|style)[^>]*>[\s\S]*?</\1>',caseSensitive:false),'')
    .replaceAll(RegExp(r'<br\s*/?>',caseSensitive:false),'\n')
    .replaceAll(RegExp(r'</(p|div|h[1-6]|li)>',caseSensitive:false),'\n')
    .replaceAll(RegExp(r'<[^>]+>'),'')
    .replaceAll('&nbsp;',' ').replaceAll('&amp;','&')
    .replaceAll('&lt;','<').replaceAll('&gt;','>')
    .trim();

  Future<void> sendInbox() async {
    if (sending || channel != 'Inbox') return;
    final title=subject.text.trim(), body=plainText;
    if (title.isEmpty || body.isEmpty || title.length>120 || body.length>1800) {
      setState(()=>feedback='Enter a subject (up to 120 characters) and message (up to 1800 characters).');
      return;
    }
    final targets=all?widget.clients.map((c)=>c.id).toList():selected.toList();
    if (targets.isEmpty) {setState(()=>feedback='Choose at least one recipient.');return;}
    final confirmed=await showDialog<bool>(context:context,builder:(dialog)=>AlertDialog(
      title:const Text('Confirm campaign delivery'),
      content:Text('Send this inbox announcement to ${targets.length} selected client(s)? This action cannot be undone.'),
      actions:[TextButton(onPressed:()=>Navigator.pop(dialog,false),child:const Text('Cancel')),
        FilledButton(onPressed:()=>Navigator.pop(dialog,true),child:const Text('Send'))]));
    if (confirmed!=true || !mounted)return;
    setState(()=>sending=true);
    var success=0;
    try {
      // Each recipient is targeted explicitly. Never pass null to manage_client
      // because that broadcasts to all clients, bypassing the selection.
      final requestIds = {for (final id in targets) id: const Uuid().v4()};
      for (final id in targets) {
        try {
          await Supabase.instance.client.rpc('manage_client',params:{
            'operation':'notify','target':id,'message':'$title\n\n$body',
            'request_id':requestIds[id],
          });
          success++;
        } catch (_) { /* Preserve partial failure count; no false success. */ }
      }
      if(mounted)setState(()=>feedback='Delivered to $success of ${targets.length} client inboxes. ${targets.length-success} failed.');
    } finally {if(mounted)setState(()=>sending=false);}
  }

  @override Widget build(BuildContext context) {
    final visible=widget.clients.where((c)=>'${c.name} ${c.email}'.toLowerCase().contains(search.text.toLowerCase())).toList();
    final theme=Theme.of(context);
    return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Text('Marketing studio',style:theme.textTheme.headlineSmall),
      const SizedBox(height:6),
      const Text('Create announcements, select your audience, and review content before sending.'),
      const SizedBox(height:20),
      SegmentedButton<String>(segments:const [
        ButtonSegment(value:'Inbox',label:Text('In-app campaign'),icon:Icon(Icons.notifications_outlined)),
        ButtonSegment(value:'Email',label:Text('Email drafts'),icon:Icon(Icons.mail_outline)),
      ],selected:{channel},onSelectionChanged:(values)=>setState(()=>channel=values.first)),
      const SizedBox(height:16),
      if(channel=='Email') Card(child:Padding(padding:const EdgeInsets.all(14),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        const Text('Email delivery not configured',style:TextStyle(fontWeight:FontWeight.bold)),
        const SizedBox(height:6),
        const Text('Prepare HTML and copy it for review. Sending is disabled until a verified sender domain, provider, consent records and unsubscribe handling are configured.'),
        const SizedBox(height:8),
        OutlinedButton.icon(onPressed:()=>Clipboard.setData(ClipboardData(text:editor.text)),icon:const Icon(Icons.copy),label:const Text('Copy HTML draft')),
      ]))),
      const SizedBox(height:12),
      DropdownButtonFormField<String>(value:template,decoration:const InputDecoration(labelText:'Template',border:OutlineInputBorder()),
        items:templates.keys.map((name)=>DropdownMenuItem(value:name,child:Text(name))).toList(),
        onChanged:(value){if(value!=null)setState((){template=value;editor.text=templates[value]!;});}),
      const SizedBox(height:12),
      TextField(controller:subject,maxLength:120,decoration:const InputDecoration(labelText:'Subject / notification title',border:OutlineInputBorder())),
      const SizedBox(height:12),
      TextField(controller:editor,minLines:6,maxLines:12,maxLength:12000,
        onChanged:(_)=>setState((){}),decoration:const InputDecoration(labelText:'HTML source',alignLabelWithHint:true,border:OutlineInputBorder())),
      const SizedBox(height:10),
      Text('Message preview (plain text)',style:theme.textTheme.titleMedium),
      const SizedBox(height:6),
      Card(child:Padding(padding:const EdgeInsets.all(16),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Text(subject.text.isEmpty?'Untitled':subject.text,style:theme.textTheme.titleLarge),
        const Divider(),
        SelectableText(plainText.isEmpty?'Your preview will appear here.':plainText),
      ]))),
      const SizedBox(height:8),
      const Text('HTML rendering is not available in this preview. Inbox messages are plain text; HTML is never executed on client devices.'),
      const SizedBox(height:18),
      Text('Audience',style:theme.textTheme.titleMedium),
      CheckboxListTile(value:all,onChanged:(v)=>setState(()=>all=v??false),title:const Text('All registered clients'),subtitle:Text('${widget.clients.length} accounts')),
      if(!all) ...[
        TextField(controller:search,onChanged:(_)=>setState((){}),decoration:const InputDecoration(prefixIcon:Icon(Icons.search),labelText:'Search clients by name or email',border:OutlineInputBorder())),
        const SizedBox(height:6),
        SizedBox(height:240,child:ListView.builder(itemCount:visible.length,itemBuilder:(context,i){
          final c=visible[i];
          return CheckboxListTile(dense:true,value:selected.contains(c.id),title:Text(c.name),subtitle:Text(c.email),
            onChanged:(v)=>setState((){if(v==true){selected.add(c.id);}else{selected.remove(c.id);}}));
        })),
      ],
      if(feedback!=null) Padding(padding:const EdgeInsets.symmetric(vertical:10),child:Text(feedback!)),
      if(channel=='Inbox') FilledButton.icon(onPressed:sending?null:sendInbox,
        icon:const Icon(Icons.send),label:Text(sending?'Sending…':'Review and send to ${all?widget.clients.length:selected.length} clients')),
    ]);
  }
}
