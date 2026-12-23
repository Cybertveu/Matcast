import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../state/receiver_provider.dart';
import '../../state/settings_provider.dart';
import '../widgets/smooth_scroll.dart';

class SettingsView extends StatefulWidget {
  const SettingsView({super.key});

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  final SmoothScrollController _scrollController = SmoothScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final settings = context.watch<SettingsProvider>();
    final strings = settings.tr(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(strings.tabSettings),
      ),
      body: Scrollbar(
        controller: _scrollController,
        thumbVisibility: true,
        child: ListView(
          controller: _scrollController,
          physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
          padding: const EdgeInsets.all(24),
          children: [
          // Section 1: General Settings
          Text(
            strings.sectionGeneral,
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          Card(
            elevation: 1,
            color: theme.colorScheme.surfaceContainer,
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.badge_outlined),
                  title: Text(strings.receiverNameTitle),
                  subtitle: Text(settings.receiverName),
                  trailing: IconButton(
                    icon: const Icon(Icons.edit_outlined),
                    tooltip: strings.editNameTitle,
                    onPressed: () => _showEditNameDialog(context, settings),
                  ),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.power_settings_new),
                  title: Text(strings.autoStartTitle),
                  subtitle: Text(strings.autoStartSubtitle),
                  value: settings.autoStart,
                  onChanged: (val) => settings.setAutoStart(val),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.fullscreen),
                  title: Text(strings.autoFullscreenTitle),
                  subtitle: Text(strings.autoFullscreenSubtitle),
                  value: settings.autoFullScreenOnConnect,
                  onChanged: (val) => settings.setAutoFullScreenOnConnect(val),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Section 2: Video & Hardware Acceleration
          Text(
            strings.sectionVideo,
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          Card(
            elevation: 1,
            color: theme.colorScheme.surfaceContainer,
            child: Column(
              children: [
                SwitchListTile(
                  secondary: const Icon(Icons.memory),
                  title: Text(strings.hwAccelTitle),
                  subtitle: Text(strings.hwAccelSubtitle),
                  value: settings.hardwareDecoding,
                  onChanged: (val) => settings.setHardwareDecoding(val),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.aspect_ratio),
                  title: Text(strings.resolutionTitle),
                  subtitle: Text(strings.resolutionSubtitle),
                  trailing: DropdownButton<String>(
                    value: '${settings.targetWidth}x${settings.targetHeight}',
                    underline: const SizedBox(),
                    items: const [
                      DropdownMenuItem(
                        value: '1920x1080',
                        child: Text('1080p (1920×1080)'),
                      ),
                      DropdownMenuItem(
                        value: '1280x720',
                        child: Text('720p (1280×720)'),
                      ),
                      DropdownMenuItem(
                        value: '2560x1440',
                        child: Text('2K (2560×1440)'),
                      ),
                      DropdownMenuItem(
                        value: '3840x2160',
                        child: Text('4K (3840×2160)'),
                      ),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        final parts = val.split('x');
                        final w = int.parse(parts[0]);
                        final h = int.parse(parts[1]);
                        context.read<ReceiverProvider>().updateStreamQuality(width: w, height: h);
                      }
                    },
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.slow_motion_video),
                  title: Text(strings.fpsTitle),
                  subtitle: Text(strings.fpsSubtitle),
                  trailing: SegmentedButton<int>(
                    segments: const [
                      ButtonSegment(value: 30, label: Text('30 FPS')),
                      ButtonSegment(value: 60, label: Text('60 FPS')),
                    ],
                    selected: {settings.targetFps},
                    onSelectionChanged: (set) {
                      context.read<ReceiverProvider>().updateStreamQuality(fps: set.first);
                    },
                  ),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.analytics_outlined),
                  title: Text(strings.showHudTitle),
                  subtitle: Text(strings.showHudSubtitle),
                  value: settings.showStreamHud,
                  onChanged: (val) => settings.setShowStreamHud(val),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Section 3: Material 3 Appearance & Language
          Text(
            strings.sectionAppearance,
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          Card(
            elevation: 1,
            color: theme.colorScheme.surfaceContainer,
            child: Column(
              children: [
                // Language
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Row(
                    children: [
                      const Icon(Icons.language),
                      const SizedBox(width: 16),
                      Text(
                        strings.languageTitle,
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const Spacer(),
                      SegmentedButton<AppLanguage>(
                        segments: [
                          ButtonSegment(value: AppLanguage.system, label: Text(strings.langSystem)),
                          ButtonSegment(value: AppLanguage.en, label: Text(strings.langEn)),
                          ButtonSegment(value: AppLanguage.ru, label: Text(strings.langRu)),
                        ],
                        selected: {settings.appLanguage},
                        onSelectionChanged: (set) => settings.setAppLanguage(set.first),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                // Theme
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Row(
                    children: [
                      const Icon(Icons.brightness_4_outlined),
                      const SizedBox(width: 16),
                      Text(
                        strings.themeTitle,
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const Spacer(),
                      SegmentedButton<ThemeMode>(
                        segments: [
                          ButtonSegment(value: ThemeMode.dark, label: Text(strings.themeDark), icon: const Icon(Icons.dark_mode)),
                          ButtonSegment(value: ThemeMode.light, label: Text(strings.themeLight), icon: const Icon(Icons.light_mode)),
                          ButtonSegment(value: ThemeMode.system, label: Text(strings.themeSystem), icon: const Icon(Icons.brightness_auto)),
                        ],
                        selected: {settings.themeMode},
                        onSelectionChanged: (set) => settings.setThemeMode(set.first),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Section 4: Network Ports & Protocols
          Text(
            strings.sectionPorts,
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          Card(
            elevation: 1,
            color: theme.colorScheme.surfaceContainer,
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.lan_outlined),
                  title: Text(strings.castPortTitle),
                  subtitle: const Text('Google Cast V2 TLS (TCP)'),
                  trailing: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Text(
                      '${settings.castPort}',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.apple),
                  title: Text(strings.airplayPortTitle),
                  subtitle: const Text('Apple AirPlay RTSP / RAOP (TCP)'),
                  trailing: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
                      ),
                    ),
                    child: const Text(
                      '7000',
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.lan_outlined),
                  title: Text(strings.miracastPortTitle),
                  subtitle: const Text('Wi-Fi Display RTSP (TCP)'),
                  trailing: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Text(
                      '${settings.miracastPort}',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Section 5: About & Project Repository
          Text(
            strings.sectionAbout,
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          Card(
            elevation: 1,
            color: theme.colorScheme.surfaceContainer,
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.code),
                  title: const Text(
                    'Cybertveu',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                  ),
                  subtitle: Text(strings.repositorySubtitle),
                  trailing: TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      backgroundColor: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                        side: BorderSide(
                          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
                        ),
                      ),
                    ),
                    onPressed: () {
                      Process.run('cmd', ['/c', 'start', '', 'https://github.com/Cybertveu/Matcast']);
                    },
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: const Text(
                      'github.com/Cybertveu/Matcast',
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  onTap: () {
                    Process.run('cmd', ['/c', 'start', '', 'https://github.com/Cybertveu/Matcast']);
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    ),
    );
  }

  void _showEditNameDialog(BuildContext context, SettingsProvider settings) {
    final strings = settings.tr(context);
    final controller = TextEditingController(text: settings.receiverName);
    final receiver = context.read<ReceiverProvider>();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(strings.editNameTitle),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(
            hintText: strings.editNameHint,
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(strings.btnCancel),
          ),
          FilledButton(
            onPressed: () {
              final newName = controller.text.trim();
              Navigator.of(ctx).pop();
              if (newName.isNotEmpty && newName != settings.receiverName) {
                receiver.updateReceiverName(newName);
                _showRestartDialog(context, settings);
              }
            },
            child: Text(strings.btnSave),
          ),
        ],
      ),
    );
  }

  void _showRestartDialog(BuildContext context, SettingsProvider settings) {
    final strings = settings.tr(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.restart_alt, color: Colors.amber),
            const SizedBox(width: 8),
            Text(strings.restartRequiredTitle),
          ],
        ),
        content: Text(strings.restartRequiredMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(strings.btnLater),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.refresh),
            label: Text(strings.btnRestartNow),
            onPressed: () {
              Navigator.of(ctx).pop();
              try {
                if (Platform.isWindows) {
                  Process.start(Platform.resolvedExecutable, ['--restart']);
                  exit(0);
                }
              } catch (_) {}
            },
          ),
        ],
      ),
    );
  }
}
