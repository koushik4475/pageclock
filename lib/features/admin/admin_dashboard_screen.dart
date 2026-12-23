import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import 'admin_service.dart';
import 'client_operations.dart';
import 'marketing_studio.dart';

class AdminDashboardScreen extends ConsumerStatefulWidget {
  const AdminDashboardScreen({super.key});
  @override
  ConsumerState<AdminDashboardScreen> createState() => _AdminDashboardScreenState();
}

class _AdminDashboardScreenState extends ConsumerState<AdminDashboardScreen> {
  String query = '';
  String section = 'Overview';
  String countryFilter = 'All countries';
  String sortOrder = 'Most focus';

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(adminDashboardProvider);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: dark ? const Color(0xFF11161F) : const Color(0xFFFBF7F2),
      body: SafeArea(child: LayoutBuilder(builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1050 && constraints.maxHeight >= 620;
        final rail = constraints.maxWidth >= 600 && constraints.maxHeight >= 480;
        final selected = _destinations.indexWhere((item) => item.label == section);
        void select(int index) => setState(() => section = _destinations[index].label);
        return Row(children: [
          if (rail) NavigationRail(
            extended: wide,
            selectedIndex: selected,
            onDestinationSelected: select,
            backgroundColor: dark ? const Color(0xFF151C28) : Colors.white,
            indicatorColor: const Color(0xFFFF7A18).withOpacity(.16),
            selectedIconTheme: const IconThemeData(color: Color(0xFFFF7A18)),
            selectedLabelTextStyle: const TextStyle(color: Color(0xFFFF7A18), fontWeight: FontWeight.w800),
            labelType: wide ? NavigationRailLabelType.none : NavigationRailLabelType.selected,
            destinations: [
              for (final item in _destinations)
                NavigationRailDestination(icon: Icon(item.icon), label: Text(item.label)),
            ],
          ),
          if (rail) const VerticalDivider(width: 1),
          Expanded(child: Column(children: [
            _AdminHeader(wide: wide, onRefresh: () => ref.invalidate(adminDashboardProvider),
              onWorkspace: () => Navigator.pop(context)),
            Expanded(child: async.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.cloud_off_outlined, size: 40),
                const SizedBox(height: 12),
                const Text('Could not load admin analytics'),
                const SizedBox(height: 12),
                FilledButton(onPressed: () => ref.invalidate(adminDashboardProvider),
                  child: const Text('Try again')),
              ])),
              data: (data) {
                final q = query.trim().toLowerCase();
                final showDirectory = section == 'Overview' || section == 'Clients';
                final clients = !showDirectory ? <AdminClient>[] : (data.clients.where((c) {
                  final matchesQuery = q.isEmpty ||
                    c.name.toLowerCase().contains(q) ||
                    c.email.toLowerCase().contains(q) ||
                    (c.friendCode ?? '').toLowerCase().contains(q) ||
                    c.id.toLowerCase().contains(q) ||
                    (c.signupCountryName ?? '').toLowerCase().contains(q) ||
                    (c.signupCountryCode ?? '').toLowerCase().contains(q);
                  final matchesCountry = countryFilter == 'All countries' ||
                    c.signupCountryName == countryFilter;
                  return matchesQuery && matchesCountry;
                }).toList()
                  ..sort((a, b) {
                    switch (sortOrder) {
                      case 'Recently joined':
                        return (b.createdAt ?? DateTime(0)).compareTo(a.createdAt ?? DateTime(0));
                      case 'Recently active':
                        return (b.lastActiveAt ?? DateTime(0)).compareTo(a.lastActiveAt ?? DateTime(0));
                      case 'Name A–Z':
                        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
                      default:
                        return b.totalFocusMs.compareTo(a.totalFocusMs);
                    }
                  }));
                return RefreshIndicator(
                  onRefresh: () => ref.refresh(adminDashboardProvider.future).then((_) {}),
                  child: ListView(padding: EdgeInsets.fromLTRB(wide ? 30 : 18, 25, wide ? 30 : 18, 36),
                    children: [
                      _AdminHeading(section: section),
                      if (section == 'Clients') Align(alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(onPressed: () => composeNotification(context, clients: data.clients),
                          icon: const Icon(Icons.campaign_outlined), label: const Text('Notify all clients'))),
                      const SizedBox(height: 22),
                      if (section == 'Overview' || section == 'Analytics') ...[
                        _AdminMetrics(data: data),
                        const SizedBox(height: 18),
                        LayoutBuilder(builder: (context, box) {
                          final trend = _AdminChartPanel(points: data.dailyFocus);
                          final countries = _AdminCountryPanel(data: data);
                          if (box.maxWidth < 840) {
                            return Column(children: [trend, const SizedBox(height: 18), countries]);
                          }
                          return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Expanded(flex: 3, child: trend),
                            const SizedBox(width: 18),
                            Expanded(flex: 2, child: countries),
                          ]);
                        }),
                        if (section == 'Overview') ...[
                          const SizedBox(height: 16),
                          const _AdminPrivacy(),
                        ],
                      ],
                      if (showDirectory) ...[
                        const SizedBox(height: 25),
                        _AdminClientDirectory(
                          clients: clients,
                          countryOptions: [
                            'All countries',
                            ...data.countryDistribution
                              .map((row) => row['countryName'] as String? ?? '')
                              .where((name) => name.isNotEmpty)
                              .toSet().toList()..sort(),
                          ],
                          selectedCountry: countryFilter,
                          onCountryChanged: (value) => setState(() => countryFilter = value),
                          sortOrder: sortOrder,
                          onSortChanged: (value) => setState(() => sortOrder = value),
                          onSearch: (value) => setState(() => query = value),
                        ),
                      ],
                      if (section == 'Activity')
                        _AdminActivityPanel(clients: data.clients),
                      if (section == 'Marketing')
                        MarketingStudio(clients: data.clients),
                      if (section == 'Settings')
                        const _AdminSettingsPanel(),
                    ]),
                );
              },
            )),
            if (!rail) NavigationBar(
              selectedIndex: selected,
              onDestinationSelected: select,
              labelBehavior: NavigationDestinationLabelBehavior.onlyShowSelected,
              destinations: [
                for (final item in _destinations)
                  NavigationDestination(icon: Icon(item.icon), label: item.label),
              ],
            ),
          ])),
        ]);
      })),
    );
  }
}

const _destinations = [
  (label: 'Overview', icon: Icons.dashboard_outlined),
  (label: 'Clients', icon: Icons.people_alt_outlined),
  (label: 'Analytics', icon: Icons.query_stats_rounded),
  (label: 'Activity', icon: Icons.history_rounded),
  (label: 'Marketing', icon: Icons.campaign_outlined),
  (label: 'Settings', icon: Icons.tune_rounded),
];

class _AdminHeader extends StatelessWidget {
  final bool wide;
  final VoidCallback onRefresh, onWorkspace;
  const _AdminHeader({required this.wide, required this.onRefresh, required this.onWorkspace});
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(height: 66, padding: EdgeInsets.symmetric(horizontal: wide ? 27 : 15),
      decoration: BoxDecoration(color: dark ? const Color(0xFF151C28) : Colors.white,
        border: Border(bottom: BorderSide(color: dark ? const Color(0xFF263042) : const Color(0xFFEDE5DC)))),
      child: Row(children: [
        if (!wide) const Icon(Icons.auto_stories_rounded, color: Color(0xFFFF7A18)),
        if (!wide) const SizedBox(width: 8),
        Expanded(child: Text('PageClock Admin', maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800,
            color: dark ? Colors.white : const Color(0xFF1A1D24)))),
        IconButton(onPressed: onRefresh, tooltip: 'Refresh analytics',
          icon: Icon(Icons.refresh_rounded, color: dark ? Colors.white : const Color(0xFF414761))),
        const SizedBox(width: 6),
        if (!wide)
          IconButton(onPressed: onWorkspace, tooltip: 'Client workspace',
            icon: const Icon(Icons.exit_to_app_rounded, color: Color(0xFFFF7A18)))
        else OutlinedButton.icon(onPressed: onWorkspace,
          icon: const Icon(Icons.person_outline_rounded, size: 17),
          label: const Text('Client workspace'),
          style: OutlinedButton.styleFrom(foregroundColor: const Color(0xFFFF7A18),
            side: BorderSide(color: const Color(0xFFFF7A18).withOpacity(.45)),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
        ),
      ]),
    );
  }
}

class _AdminHeading extends StatelessWidget {
  final String section;
  const _AdminHeading({required this.section});
  @override
  Widget build(BuildContext context) {
    final title = switch (section) {
      'Clients' => 'Client directory',
      'Analytics' => 'Community analytics',
      'Activity' => 'Recent registrations',
      'Marketing' => 'Marketing studio',
      'Settings' => 'Admin settings',
      _ => 'Community overview',
    };
    return Text(title, style: Theme.of(context).textTheme.headlineMedium?.copyWith(
      fontWeight: FontWeight.w800, letterSpacing: -.7));
  }
}

class _AdminMetrics extends StatelessWidget {
  final AdminDashboardData data;
  const _AdminMetrics({required this.data});
  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final minWidth = MediaQuery.textScalerOf(context).scale(150);
      final columns = ((constraints.maxWidth + 12) / (minWidth + 12)).floor().clamp(1, 5);
      final width = (constraints.maxWidth - 12 * (columns - 1)) / columns;
      final cards = [
        _AdminMetric(label: 'Total clients', value: data.totalClients.toString(),
          icon: Icons.people_alt_outlined, tint: const Color(0xFFFF7A18), foot: 'Registered accounts'),
        _AdminMetric(label: 'Active today', value: data.activeToday.toString(),
          icon: Icons.bolt_rounded, tint: const Color(0xFF16A36A), foot: 'Today'),
        _AdminMetric(label: 'Active · 7 days', value: data.activeSevenDays.toString(),
          icon: Icons.calendar_month_outlined, tint: const Color(0xFF1688D4), foot: 'Last 7 days'),
        _AdminMetric(label: 'Total focus time', value: formatAdminDuration(data.totalFocusMs),
          icon: Icons.timer_outlined, tint: const Color(0xFF8755D9),
          foot: data.totalSessions.toString() + ' recorded sessions'),
        _AdminMetric(label: 'Countries reached', value: data.countriesReached.toString(),
          icon: Icons.public_rounded, tint: const Color(0xFF0F9D9A),
          foot: data.countryDetectedClients.toString() + ' clients detected'),
      ];
      return Wrap(spacing: 12, runSpacing: 12, children: [
        for (final card in cards) SizedBox(width: width, child: card),
      ]);
    });
  }
}

class _AdminMetric extends StatelessWidget {
  final String label, value, foot;
  final IconData icon;
  final Color tint;
  const _AdminMetric({required this.label, required this.value, required this.icon,
    required this.tint, required this.foot});
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : const Color(0xFF171A35);
    return Container(padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: dark ? const Color(0xFF191C2B) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: dark ? Colors.white10 : const Color(0xFFE7E9F2)),
        boxShadow: dark ? null : [BoxShadow(color: const Color(0xFF28305B).withOpacity(.035),
          blurRadius: 14, offset: const Offset(0, 4))]),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Container(width: 34, height: 34, decoration: BoxDecoration(
            color: tint.withOpacity(.11), borderRadius: BorderRadius.circular(10)),
            child: Icon(icon, color: tint, size: 19)),
          const SizedBox(height: 12),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            FittedBox(fit: BoxFit.scaleDown, child: Text(value,
              style: TextStyle(fontSize: 21, fontWeight: FontWeight.w900,
                letterSpacing: -.6, color: fg))),
            Text(label,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: fg)),
            Text(foot,
              style: TextStyle(fontSize: 12, color: dark ? Colors.white70 : const Color(0xFF59647A))),
          ]),
        ]),
    );
  }
}

class _AdminChartPanel extends StatelessWidget {
  final List<AdminDailyPoint> points;
  const _AdminChartPanel({required this.points});
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(padding: const EdgeInsets.fromLTRB(18, 17, 18, 13),
      decoration: BoxDecoration(color: dark ? const Color(0xFF191C2B) : Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: dark ? Colors.white10 : const Color(0xFFE7E9F2)),
        boxShadow: dark ? null : [BoxShadow(color: const Color(0xFF28305B).withOpacity(.035),
          blurRadius: 14, offset: const Offset(0, 4))]),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(width: 34, height: 34, decoration: BoxDecoration(
            color: const Color(0xFFFF7A18).withOpacity(.10), borderRadius: BorderRadius.circular(10)),
            child: const Icon(Icons.bar_chart_rounded, color: Color(0xFFFF7A18), size: 19)),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Community focus time', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w900)),
            Text('Daily focus across all clients · last 30 days',
              style: TextStyle(fontSize: 10, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ])),
          Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(color: const Color(0xFFEFEEFF), borderRadius: BorderRadius.circular(8)),
            child: const Text('30 DAYS', style: TextStyle(color: Color(0xFFFF7A18),
              fontSize: 9, fontWeight: FontWeight.w900))),
        ]),
        const SizedBox(height: 18),
        SizedBox(height: 205, child: _AdminFocusChart(points: points)),
      ]),
    );
  }
}

class _AdminFocusChart extends StatelessWidget {
  final List<AdminDailyPoint> points;
  const _AdminFocusChart({required this.points});
  @override
  Widget build(BuildContext context) {
    if (points.isEmpty) return const Center(child: Text('No focus activity recorded yet.'));
    final cs = Theme.of(context).colorScheme;
    final maxHours = points.fold<double>(1, (m, p) =>
      p.focusMs / 3600000 > m ? p.focusMs / 3600000 : m);
    return BarChart(BarChartData(maxY: maxHours * 1.2,
      gridData: FlGridData(show: true, drawVerticalLine: false,
        getDrawingHorizontalLine: (_) => FlLine(color: cs.outlineVariant.withOpacity(.45))),
      borderData: FlBorderData(show: false),
      titlesData: FlTitlesData(
        topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        leftTitles: AxisTitles(sideTitles: SideTitles(showTitles: true, reservedSize: 32,
          getTitlesWidget: (v, _) => Text(v.toStringAsFixed(0) + 'h',
            style: TextStyle(fontSize: 9, color: cs.onSurfaceVariant)))),
        bottomTitles: AxisTitles(sideTitles: SideTitles(showTitles: true, reservedSize: 23,
          getTitlesWidget: (v, _) {
            final i = v.toInt();
            if (i < 0 || i >= points.length || i % 5 != 0) return const SizedBox.shrink();
            return Padding(padding: const EdgeInsets.only(top: 6),
              child: Text(points[i].date.day.toString(),
                style: TextStyle(fontSize: 9, color: cs.onSurfaceVariant)));
          })),
      ),
      barGroups: [for (var i = 0; i < points.length; i++)
        BarChartGroupData(x: i, barRods: [BarChartRodData(
          toY: points[i].focusMs / 3600000, width: points.length > 20 ? 6 : 12,
          color: const Color(0xFF6257E8),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
        )])],
    ));
  }
}

class _AdminClientDirectory extends StatefulWidget {
  final List<AdminClient> clients;
  final List<String> countryOptions;
  final String selectedCountry;
  final ValueChanged<String> onCountryChanged;
  final String sortOrder;
  final ValueChanged<String> onSortChanged;
  final ValueChanged<String> onSearch;
  const _AdminClientDirectory({
    required this.clients,
    required this.countryOptions,
    required this.selectedCountry,
    required this.onCountryChanged,
    required this.sortOrder,
    required this.onSortChanged,
    required this.onSearch,
  });
  @override
  State<_AdminClientDirectory> createState() => _AdminClientDirectoryState();
}

class _AdminClientDirectoryState extends State<_AdminClientDirectory> {
  static const _pageSize = 50;
  int _page = 0;

  @override
  Widget build(BuildContext context) {
    final clients = widget.clients;
    final countryOptions = widget.countryOptions;
    final selectedCountry = widget.selectedCountry;
    final onCountryChanged = widget.onCountryChanged;
    final sortOrder = widget.sortOrder;
    final onSortChanged = widget.onSortChanged;
    final onSearch = widget.onSearch;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? Colors.white70 : const Color(0xFF59647A);
    final clientsWithSyncedSessions =
        clients.where((client) => client.sessionCount > 0).length;
    final totalSyncedSessions =
        clients.fold<int>(0, (total, client) => total + client.sessionCount);
    final lastPage = clients.isEmpty ? 0 : (clients.length - 1) ~/ _pageSize;
    final effectivePage = _page > lastPage ? lastPage : _page;
    return Container(padding: const EdgeInsets.all(17),
      decoration: BoxDecoration(color: dark ? const Color(0xFF191C2B) : Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: dark ? Colors.white10 : const Color(0xFFE7E9F2))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Clients', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
            SizedBox(height: 3),
            Text('Registered accounts and reading analytics', style: TextStyle(fontSize: 10)),
          ])),
          Text(clients.length.toString() + ' shown', style: TextStyle(fontSize: 10, color: muted)),
        ]),
        const SizedBox(height: 5),
        Text(
          '${clientsWithSyncedSessions} of ${clients.length} shown clients have synced activity · ${totalSyncedSessions} sessions received',
          style: TextStyle(fontSize: 10, color: muted),
        ),
        const SizedBox(height: 13),
        TextField(onChanged: (value) { if (_page != 0) setState(() => _page = 0); onSearch(value); }, decoration: InputDecoration(
          hintText: 'Search by name, email, or Client ID', prefixIcon: const Icon(Icons.search_rounded, size: 19),
          isDense: true, filled: true,
          fillColor: dark ? Colors.white.withOpacity(.045) : const Color(0xFFF7F8FC),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(11),
            borderSide: BorderSide(color: dark ? Colors.white12 : const Color(0xFFE8EAF2))),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(11),
            borderSide: BorderSide(color: dark ? Colors.white12 : const Color(0xFFE8EAF2))),
        )),
        const SizedBox(height: 10),
        LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 560;
          final country = DropdownButtonFormField<String>(
            value: selectedCountry,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: 'Country',
              isDense: true,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            ),
            items: countryOptions.map((value) => DropdownMenuItem(
              value: value, child: Text(value, overflow: TextOverflow.ellipsis),
            )).toList(),
            onChanged: (value) { if (value != null) { if (_page != 0) setState(() => _page = 0); onCountryChanged(value); } },
          );
          final sort = DropdownButtonFormField<String>(
            value: sortOrder,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: 'Sort by',
              isDense: true,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            ),
            items: const ['Most focus', 'Recently active', 'Recently joined', 'Name A–Z']
              .map((value) => DropdownMenuItem(value: value, child: Text(value))).toList(),
            onChanged: (value) { if (value != null) { if (_page != 0) setState(() => _page = 0); onSortChanged(value); } },
          );
          if (compact) return Column(children: [
            country, const SizedBox(height: 9), sort,
          ]);
          return Row(children: [
            Expanded(child: country), const SizedBox(width: 10), Expanded(child: sort),
          ]);
        }),
        const SizedBox(height: 10),
        if (clients.isEmpty) Padding(padding: const EdgeInsets.all(24),
          child: Center(child: Text('No clients match your search.', style: TextStyle(color: muted))))
        else ...clients.skip(effectivePage * _pageSize).take(_pageSize).map((c) => _AdminClientRow(client: c, onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => AdminClientDetailScreen(client: c))))),
        if (clients.length > _pageSize) ...[
          const SizedBox(height: 12),
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            Expanded(
              child: Text(
                'Page ${effectivePage + 1} of ${(clients.length / _pageSize).ceil()} · ${clients.length} clients',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: muted),
              ),
            ),
            Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(tooltip: 'Previous page', onPressed: effectivePage == 0 ? null : () => setState(() => _page = effectivePage - 1), icon: const Icon(Icons.chevron_left_rounded)),
              IconButton(tooltip: 'Next page', onPressed: effectivePage >= lastPage ? null : () => setState(() => _page = effectivePage + 1), icon: const Icon(Icons.chevron_right_rounded)),
            ]),
          ]),
        ],
        const SizedBox(height: 8),
        Row(children: [
          const Icon(Icons.lock_outline_rounded, size: 14, color: Color(0xFFFF7A18)),
          const SizedBox(width: 6),
          Expanded(child: Text('Analytics only · private reading notes and session content are never displayed.',
            style: TextStyle(fontSize: 10, color: muted))),
        ]),
      ]),
    );
  }
}

class _AdminClientRow extends StatelessWidget {
  final AdminClient client;
  final VoidCallback onTap;
  const _AdminClientRow({required this.client, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? Colors.white70 : const Color(0xFF59647A);
    return Padding(padding: const EdgeInsets.symmetric(vertical: 6),
      child: InkWell(onTap: onTap, borderRadius: BorderRadius.circular(14),
        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: Row(children: [
          _Avatar(url: client.avatarUrl, name: client.name, radius: 20),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 2,
              children: [
                Text(client.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
                if (client.friendCode != null && client.friendCode!.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: dark ? Colors.white.withOpacity(.06) : const Color(0xFFF3F4F8),
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: dark ? Colors.white12 : const Color(0xFFE2E6EF)),
                    ),
                    child: Text(
                      client.friendCode!,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace',
                        letterSpacing: 0.2,
                        color: muted,
                      ),
                    ),
                  ),
              ],
            ),
            Text('${client.email} · ${client.signupCountryName ?? 'Country unknown'}',
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: muted)),
            const SizedBox(height: 3),
            Text(
              '${client.sessionCount} synced sessions · ${formatAdminDuration(client.totalFocusMs)} focus · Last active ${_dateTime(client.lastActiveAt)}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: muted),
            ),
          ])),
          if (MediaQuery.sizeOf(context).width > 540) ...[
            const SizedBox(width: 13),
            Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: dark ? const Color(0xFF132B1E) : const Color(0xFFE8F8EF),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0xFF22C55E).withOpacity(.35)),
              ),
              child: Text('${client.currentStreak}d streak',
                style: const TextStyle(fontSize: 10, color: Color(0xFF22C55E), fontWeight: FontWeight.w800))),
          ],
          const SizedBox(width: 4),
          Icon(Icons.chevron_right_rounded, size: 18, color: muted),
          ]),
        ),
      ),
    );
  }
}

class _AdminPrivacy extends StatelessWidget {
  const _AdminPrivacy();
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF18202D) : const Color(0xFFFFF4EA),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFFF7A18).withOpacity(.28)),
      ),
      child: Row(children: [
        const Icon(Icons.verified_user_outlined, color: Color(0xFFFF7A18), size: 18),
        const SizedBox(width: 10),
        Expanded(child: Text(
          'Privacy first · Only aggregated reading statistics are visible. Streaks use the 10-minute default; custom thresholds stay device-local.',
          style: TextStyle(color: dark ? const Color(0xFFD6DCE8) : const Color(0xFF5A3B22), fontSize: 11, fontWeight: FontWeight.w600),
        )),
      ]),
    );
  }
}

class _AdminCountryPanel extends StatelessWidget {
  final AdminDashboardData data;
  const _AdminCountryPanel({required this.data});
  @override
  Widget build(BuildContext context) {
    final rows = data.countryDistribution.take(8).toList();
    final total = rows.fold<int>(0, (sum, row) => sum + ((row['clients'] as num?)?.toInt() ?? 0));
    return _AdminPanelCard(title: 'Onboarding by country',
      subtitle: 'Country inferred at signup · country-level only',
      child: rows.isEmpty
        ? Text('No signup countries detected yet. Configure the Auth Hook and import the local country database.',
            style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant))
        : Column(children: [
            for (final row in rows) Padding(padding: const EdgeInsets.symmetric(vertical: 7),
              child: Row(children: [
                SizedBox(width: 42, child: Text(row['countryCode'] as String? ?? '—',
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w900))),
                Expanded(child: Text(row['countryName'] as String? ?? 'Unknown',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700))),
                Text('${row['clients']}',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w900)),
                const SizedBox(width: 10),
                SizedBox(width: 76, child: LinearProgressIndicator(
                  value: total == 0 ? 0 : ((row['clients'] as num).toDouble() / total),
                  minHeight: 6, borderRadius: BorderRadius.circular(8))),
              ])),
          ]),
      footer: Align(alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: () => launchUrl(Uri.parse('https://db-ip.com'),
            mode: LaunchMode.externalApplication),
          icon: const Icon(Icons.open_in_new_rounded, size: 14),
          label: const Text('IP Geolocation by DB-IP'),
          style: TextButton.styleFrom(textStyle: const TextStyle(fontSize: 10)),
        )),
    );
  }
}

class _AdminActivityPanel extends StatelessWidget {
  final List<AdminClient> clients;
  const _AdminActivityPanel({required this.clients});
  @override
  Widget build(BuildContext context) {
    final recent = clients.where((c) => c.createdAt != null).toList()
      ..sort((a, b) => b.createdAt!.compareTo(a.createdAt!));
    return _AdminPanelCard(title: 'Onboarding activity',
      subtitle: 'Newest client registrations · this is not an administrative audit log',
      child: recent.isEmpty
        ? const Text('No registered client accounts to display.')
        : Column(children: [
            for (final client in recent.take(30)) ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const CircleAvatar(child: Icon(Icons.person_add_alt_1_rounded, size: 18)),
              title: Text(client.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
              subtitle: Text('${client.email} · ${client.signupCountryName ?? 'Country unknown'}',
                maxLines: 2, overflow: TextOverflow.ellipsis),
              trailing: Text(_date(client.createdAt), style: const TextStyle(fontSize: 10)),
            ),
          ]));
  }
}

class _AdminSettingsPanel extends StatelessWidget {
  const _AdminSettingsPanel();
  @override
  Widget build(BuildContext context) => _AdminPanelCard(
    title: 'Security & data configuration',
    subtitle: 'Read-only operational checks',
    child: Column(children: const [
      _AdminSettingRow(label: 'Admin authorization', value: 'Server-side allowlist'),
      _AdminSettingRow(label: 'Country precision', value: 'Country only · no raw IP retained'),
      _AdminSettingRow(label: 'Country source', value: 'Locally imported DB-IP Lite ranges'),
      _AdminSettingRow(label: 'Reading content', value: 'Private · not exposed in admin'),
      _AdminSettingRow(label: 'Audit history', value: 'Account operations recorded on server'),
    ]));
}

class _AdminSettingRow extends StatelessWidget {
  final String label, value;
  const _AdminSettingRow({required this.label, required this.value});
  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.symmetric(vertical: 9),
    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Expanded(child: Text(label, style: TextStyle(fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant))),
      const SizedBox(width: 12),
      Flexible(child: Text(value, textAlign: TextAlign.end,
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800))),
    ]));
}

class _AdminPanelCard extends StatelessWidget {
  final String title, subtitle;
  final Widget child;
  final Widget? footer;
  const _AdminPanelCard({required this.title, required this.subtitle, required this.child, this.footer});
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(color: Theme.of(context).colorScheme.surface,
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: Theme.of(context).colorScheme.outlineVariant)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
      const SizedBox(height: 4),
      Text(subtitle, style: TextStyle(fontSize: 11,
        color: Theme.of(context).colorScheme.onSurfaceVariant)),
      const SizedBox(height: 14), child,
      if (footer != null) ...[const SizedBox(height: 10), footer!],
    ]));
}
class AdminClientDetailScreen extends StatelessWidget {
  final AdminClient client;
  const AdminClientDetailScreen({super.key, required this.client});
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final bg = dark ? const Color(0xFF11161F) : const Color(0xFFFBF7F2);
    final cardBg = dark ? const Color(0xFF18202D) : Colors.white;
    final border = dark ? const Color(0xFF263042) : const Color(0xFFEDE5DC);
    final muted = dark ? const Color(0xFF9FB2BC) : const Color(0xFF59647A);
    final entries = client.dailyFocusMs.entries.toList()..sort((a,b) => a.key.compareTo(b.key));
    final points = entries.skip(entries.length > 30 ? entries.length - 30 : 0).map((e) =>
      AdminDailyPoint(DateTime.tryParse(e.key) ?? DateTime.now(), e.value)).toList();

    return Scaffold(
      backgroundColor: bg,
      body: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 36),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Branded Hero Banner (matches Client Profile)
                Container(
                  width: double.infinity,
                  height: 200,
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFFFF7A18), Color(0xFFEA580C)],
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Stack(
                      children: [
                        Positioned(
                          left: 8,
                          top: 6,
                          child: IconButton(
                            tooltip: 'Back',
                            onPressed: () => Navigator.of(context).maybePop(),
                            icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                          ),
                        ),
                        Align(
                          alignment: Alignment.bottomCenter,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 16),
                            child: Container(
                              padding: const EdgeInsets.all(4),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: Colors.white, width: 3),
                              ),
                              child: _Avatar(url: client.avatarUrl, name: client.name, radius: 46),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  client.name,
                                  style: TextStyle(
                                    fontSize: 24,
                                    fontWeight: FontWeight.w900,
                                    color: dark ? Colors.white : const Color(0xFF1A1D24),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Builder(builder: (context) {
                                  final clientId = client.friendCode?.trim() ?? '';
                                  if (clientId.isEmpty) return const SizedBox.shrink();
                                  return Tooltip(
                                    message: 'Copy Client ID',
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () {
                                        Clipboard.setData(ClipboardData(text: clientId));
                                        ScaffoldMessenger.of(context).showSnackBar(
                                          SnackBar(content: Text('Copied Client ID: $clientId')),
                                        );
                                      },
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                        decoration: BoxDecoration(
                                          color: dark ? Colors.white.withOpacity(.07) : const Color(0xFFF3F4F8),
                                          borderRadius: BorderRadius.circular(8),
                                          border: Border.all(color: dark ? Colors.white12 : const Color(0xFFE2E6EF)),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Flexible(
                                              child: Text(
                                                clientId,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w700,
                                                  fontFamily: 'monospace',
                                                  letterSpacing: 0.3,
                                                  color: dark ? const Color(0xFFD6DCE8) : const Color(0xFF374151),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 5),
                                            Icon(Icons.copy_rounded, size: 12, color: muted),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                }),
                                const SizedBox(height: 6),
                                Text(client.email, style: TextStyle(fontSize: 13, color: muted)),
                                const SizedBox(height: 4),
                                Text(
                                  'Joined ${_date(client.createdAt)} · ${client.signupCountryName ?? 'Country unknown'}',
                                  style: TextStyle(fontSize: 12, color: muted),
                                ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: const Color(0xFF132B1E),
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(color: const Color(0xFF22C55E).withOpacity(.4)),
                            ),
                            child: Text(
                              '${client.currentStreak}d streak',
                              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: Color(0xFF22C55E)),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      ClientActions(id: client.id, name: client.name),
                      const SizedBox(height: 22),
                      LayoutBuilder(builder: (context, box) => GridView(
                        shrinkWrap: true, physics: const NeverScrollableScrollPhysics(),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: box.maxWidth > 860 ? 5 : box.maxWidth > 600 ? 3 : 2,
                          crossAxisSpacing: 12, mainAxisSpacing: 12, mainAxisExtent: 108,
                        ),
                        children: [
                          _Metric('Lifetime focus', formatAdminDuration(client.totalFocusMs), Icons.timer_rounded, const Color(0xFFFF7A18)),
                          _Metric('This week', formatAdminDuration(client.weekFocusMs), Icons.date_range_rounded, const Color(0xFF38BDF8)),
                          _Metric('Today', formatAdminDuration(client.todayFocusMs), Icons.today_rounded, const Color(0xFF22C55E)),
                          _Metric('Current streak', '${client.currentStreak} days', Icons.local_fire_department_rounded, const Color(0xFFF59E0B)),
                          _Metric('Best streak', '${client.bestStreak} days', Icons.emoji_events_rounded, const Color(0xFFA78BFA)),
                        ])),
                      const SizedBox(height: 20),
                      Container(
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Daily focus activity', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900)),
                            const SizedBox(height: 3),
                            Text('Based on completed synced sessions (last 30 days)', style: TextStyle(fontSize: 11, color: muted)),
                            const SizedBox(height: 16),
                            SizedBox(height: 220, child: _Chart(points)),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                      Container(
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Account activity', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900)),
                            const SizedBox(height: 3),
                            Text('Usage metadata only · private notes are never exposed', style: TextStyle(fontSize: 11, color: muted)),
                            const SizedBox(height: 12),
                            _Info('Client ID', (client.friendCode?.trim().isNotEmpty ?? false) ? client.friendCode!.trim() : '—'),
                            _Info('Completed sessions', client.sessionCount.toString()),
                            _Info('Last active', _dateTime(client.lastActiveAt)),
                            _Info('Last sign-in', _dateTime(client.lastSignInAt)),
                            _Info('Signup country', client.signupCountryName ?? 'Unknown / not detected'),
                            _Info('Country code', client.signupCountryCode ?? '—'),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Metric extends StatelessWidget {
  final String label, value;
  final IconData icon;
  final Color color;
  const _Metric(this.label, this.value, this.icon, this.color);
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: cs.surface, borderRadius: BorderRadius.circular(17),
        border: Border.all(color: cs.outlineVariant.withOpacity(.7))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Icon(icon, color: color, size: 20),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            FittedBox(fit: BoxFit.scaleDown, child: Text(value,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900))),
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
          ]),
        ]));
  }
}

class _Avatar extends StatelessWidget {
  final String? url, name;
  final double radius;
  const _Avatar({required this.url, required this.name, required this.radius});
  @override
  Widget build(BuildContext context) {
    final initial =
        (name == null || name!.isEmpty) ? '?' : name!.substring(0, 1).toUpperCase();
    final fallback = Text(initial);
    final trimmed = url?.trim();
    if (trimmed == null || !trimmed.startsWith('https://')) {
      return CircleAvatar(radius: radius, child: fallback);
    }
    return CircleAvatar(
      radius: radius,
      child: ClipOval(
        child: Image.network(
          trimmed,
          width: radius * 2,
          height: radius * 2,
          fit: BoxFit.cover,
          webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
          errorBuilder: (_, __, ___) => fallback,
        ),
      ),
    );
  }
}

class _Chart extends StatelessWidget {
  final List<AdminDailyPoint> points;
  const _Chart(this.points);
  @override
  Widget build(BuildContext context) {
    if (points.isEmpty) return const Center(child: Text('No activity recorded yet.'));
    final cs = Theme.of(context).colorScheme;
    final maxHours = points.fold<double>(1, (m,p) =>
      p.focusMs / 3600000 > m ? p.focusMs / 3600000 : m);
    return BarChart(BarChartData(maxY: maxHours * 1.2,
      gridData: FlGridData(show: true, drawVerticalLine: false,
        getDrawingHorizontalLine: (_) => FlLine(color: cs.outlineVariant.withOpacity(.4))),
      borderData: FlBorderData(show: false),
      titlesData: FlTitlesData(
        topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        leftTitles: AxisTitles(sideTitles: SideTitles(showTitles: true, reservedSize: 30,
          getTitlesWidget: (v,_) => Text(v.toStringAsFixed(0),
            style: TextStyle(fontSize: 9, color: cs.onSurfaceVariant)))),
        bottomTitles: AxisTitles(sideTitles: SideTitles(showTitles: true, reservedSize: 25,
          getTitlesWidget: (v,_) {
            final i = v.toInt();
            if (i < 0 || i >= points.length || i % 5 != 0) return const SizedBox.shrink();
            return Padding(padding: const EdgeInsets.only(top: 6),
              child: Text(points[i].date.day.toString(),
                style: TextStyle(fontSize: 9, color: cs.onSurfaceVariant)));
          })),
      ),
      barGroups: [for (var i=0; i<points.length; i++) BarChartGroupData(x:i,
        barRods: [BarChartRodData(toY: points[i].focusMs / 3600000,
          width: points.length > 20 ? 5 : 12, color: cs.primary,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(4)))])],
    ));
  }
}

class _Info extends StatelessWidget {
  final String label, value;
  const _Info(this.label, this.value);
  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.symmetric(vertical: 9),
    child: Row(children: [
      Expanded(child: Text(label, style: TextStyle(fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant))),
      const SizedBox(width: 12),
      Flexible(child: Text(value, textAlign: TextAlign.end,
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800))),
    ]));
}

String _date(DateTime? d) => d == null ? '—' :
  d.day.toString().padLeft(2,'0') + '/' + d.month.toString().padLeft(2,'0') + '/' + d.year.toString();
String _dateTime(DateTime? d) => d == null ? '—' :
  _date(d) + ' · ' + d.hour.toString().padLeft(2,'0') + ':' + d.minute.toString().padLeft(2,'0');
