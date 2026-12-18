// The on-device engine's Linux files, read and written from the app for what
// DSH has no remote method for (user skills and the user's AGENTS.md in a
// profile share). The guest root is the rootfs under the app's files dir
// (RuntimeInstaller.kt: `filesDir/runtime/rootfs`); DSH home is `/root/.dsh`.
// The files are small; IO is synchronous.

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../runtime/local_paths.dart';
import 'share_models.dart';

/// The app-managed global AGENTS.md starts with this (GuestSetup.kt); such a
/// file is the app's, not the person's.
const managedAgentsMarker = '<!-- dsh-app:managed';

/// One user skill found on disk.
class LocalSkill {
  const LocalSkill({required this.skill, this.description});

  final SharedSkill skill;

  /// `description` from the front matter.
  final String? description;

  String get name => skill.name;
}

class GuestFs {
  GuestFs(this.root);

  /// The rootfs directory (guest `/`).
  final Directory root;

  /// Guest DSH home.
  static const dshHome = '/root/.dsh';

  /// Guest shared agents home (`$DSH_AGENTS_HOME` default).
  static const agentsHome = '/root/.agents';

  /// Where imported skills go.
  static const skillsRoot = '$dshHome/skills';

  /// Where an imported AGENTS.md goes: the shared agents root, loaded after
  /// DSH home's (app-managed) one.
  static const importedAgentsMd = '$agentsHome/AGENTS.md';

  /// The on-device rootfs; null when the runtime isn't installed.
  static Future<GuestFs?> local() async {
    try {
      final dir = Directory(LocalPaths.root ?? '${(await getApplicationSupportDirectory()).path}/runtime/rootfs');
      return dir.existsSync() ? GuestFs(dir) : null;
    } catch (_) {
      return null;
    }
  }

  File file(String guestPath) => File('${root.path}/${guestPath.replaceFirst(RegExp(r'^/+'), '')}');

  Directory dir(String guestPath) => Directory('${root.path}/${guestPath.replaceFirst(RegExp(r'^/+'), '')}');

  /// The person's own AGENTS.md text: DSH home's unless the app manages it,
  /// else the shared agents root's. Null when there is none.
  Future<String?> readUserAgentsMd() async {
    for (final path in ['$dshHome/AGENTS.md', importedAgentsMd]) {
      final f = file(path);
      try {
        if (!f.existsSync() || f.lengthSync() > ProfileShare.maxAgentsMdChars * 4) continue;
        final text = f.readAsStringSync();
        if (text.trimLeft().startsWith(managedAgentsMarker) || text.trim().isEmpty) continue;
        return text.length <= ProfileShare.maxAgentsMdChars ? text : null;
      } catch (_) {}
    }
    return null;
  }

  /// The text an import would replace (null: the file doesn't exist).
  Future<String?> readImportedAgentsMd() async {
    final f = file(importedAgentsMd);
    try {
      return f.existsSync() ? f.readAsStringSync() : null;
    } catch (_) {
      return null;
    }
  }

  /// User skills from DSH home and the shared agents root (`<name>/SKILL.md`
  /// folders with their small text files, or flat `<name>.md`). The first
  /// root wins a name, as in DSH's own rank order.
  Future<List<LocalSkill>> readUserSkills() async {
    final out = <String, LocalSkill>{};
    for (final rootPath in [skillsRoot, '$agentsHome/skills']) {
      final d = dir(rootPath);
      if (!d.existsSync()) continue;
      final entries = d.listSync(followLinks: false)..sort((a, b) => a.path.compareTo(b.path));
      for (final entry in entries) {
        final base = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (base.startsWith('.')) continue;
        try {
          if (entry is Directory) {
            final skillMd = File('${entry.path}/SKILL.md');
            if (!skillMd.existsSync()) continue;
            final files = _readFolder(entry);
            if (files == null || !files.containsKey('SKILL.md')) continue;
            final name = _frontMatter(files['SKILL.md']!)['name'] ?? base;
            if (!_validName(base) || out.containsKey(base)) continue;
            out[base] = LocalSkill(
              skill: SharedSkill(name: base, files: files),
              description: _frontMatter(files['SKILL.md']!)['description'] ?? (name == base ? null : name),
            );
          } else if (entry is File && base.endsWith('.md')) {
            final name = base.substring(0, base.length - 3);
            if (!_validName(name) || out.containsKey(name) || entry.lengthSync() > SharedSkill.maxFileChars) continue;
            final text = entry.readAsStringSync();
            out[name] = LocalSkill(
              skill: SharedSkill(name: name, files: {'SKILL.md': text}),
              description: _frontMatter(text)['description'],
            );
          }
        } catch (_) {
          // Unreadable or binary: not offered.
        }
      }
    }
    return out.values.toList();
  }

  static bool _validName(String name) => RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$').hasMatch(name);

  /// Text files of a skill folder (≤ 12, ≤ 64 KB each, three levels deep);
  /// null when it holds something that can't travel (binaries, too large).
  static Map<String, String>? _readFolder(Directory folder) {
    final files = <String, String>{};
    final prefix = folder.path.endsWith('/') ? folder.path : '${folder.path}/';
    for (final entity in folder.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = entity.path.substring(prefix.length);
      if (!SharedSkill.isSafePath(rel)) {
        if (rel.split('/').any((s) => s.startsWith('.'))) continue;
        return null;
      }
      if (files.length >= SharedSkill.maxFiles || entity.lengthSync() > SharedSkill.maxFileChars) return null;
      try {
        files[rel] = utf8.decode(entity.readAsBytesSync());
      } on FormatException {
        return null;
      }
    }
    return files;
  }

  /// `name` / `description` of a YAML front matter (single-line values).
  static Map<String, String> _frontMatter(String text) {
    final match = RegExp(r'^---\r?\n([\s\S]*?)\r?\n---').firstMatch(text);
    if (match == null) return const {};
    final out = <String, String>{};
    for (final line in match.group(1)!.split('\n')) {
      final m = RegExp(r'^(name|description):\s*(.+?)\s*$').firstMatch(line);
      if (m == null) continue;
      var value = m.group(2)!;
      if (value.length >= 2 && (value.startsWith('"') || value.startsWith("'")) && value.endsWith(value[0])) {
        value = value.substring(1, value.length - 1);
      }
      out[m.group(1)!] = value;
    }
    return out;
  }

  /// Text of skill [name] in DSH home, by relative path; null when absent.
  Map<String, String>? readSkill(String name) {
    final folder = dir('$skillsRoot/$name');
    if (folder.existsSync()) return _readFolder(folder);
    final flat = file('$skillsRoot/$name.md');
    if (flat.existsSync()) {
      try {
        return {'SKILL.md': flat.readAsStringSync()};
      } catch (_) {}
    }
    return null;
  }

  /// Complete, bounded bytes for a destructive import. Unlike [readSkill],
  /// this never silently drops files that cannot travel in a share code.
  /// Null means absent; an unsafe or unreadable existing skill throws.
  Map<String, List<int>>? readSkillForImport(String name) {
    if (!_validName(name)) throw const FormatException('invalid skill name');
    final root = dir(skillsRoot);
    final List<FileSystemEntity> entries;
    try {
      entries = root.listSync(followLinks: false);
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 2) return null; // Missing skills root.
      rethrow;
    }
    final folderPath = '${root.path}/$name';
    final flatPath = '${root.path}/$name.md';
    final matches = entries.where((entry) => entry.path == folderPath || entry.path == flatPath).toList();
    if (matches.isEmpty) return null;
    if (matches.length != 1) throw const FormatException('ambiguous skill files');
    final files = <String, List<int>>{};
    var entriesRead = 0;
    void read(File source, String relative) {
      if (FileSystemEntity.typeSync(source.path, followLinks: false) != FileSystemEntityType.file) {
        throw const FormatException('unsupported skill entry');
      }
      if (!SharedSkill.isSafePath(relative) || files.length >= SharedSkill.maxFiles) {
        throw const FormatException('skill cannot be backed up completely');
      }
      final input = source.openSync();
      try {
        final bytes = input.readSync(SharedSkill.maxFileChars + 1);
        if (bytes.length > SharedSkill.maxFileChars) throw const FormatException('skill file too large');
        utf8.decode(bytes); // Validate text, but preserve the original bytes (including BOM).
        files[relative] = bytes;
      } finally {
        input.closeSync();
      }
    }

    void walk(Directory directory, String prefix) {
      for (final entry in directory.listSync(followLinks: false)) {
        if (++entriesRead > SharedSkill.maxFiles * 4) throw const FormatException('too many skill entries');
        final relative = '$prefix${entry.path.substring(directory.path.length + 1)}';
        if (!SharedSkill.isSafePath(relative)) throw const FormatException('unsupported skill entry');
        if (entry is File) {
          read(entry, relative);
        } else if (entry is Directory &&
            FileSystemEntity.typeSync(entry.path, followLinks: false) == FileSystemEntityType.directory &&
            relative.split('/').length < 4) {
          walk(entry, '$relative/');
        } else {
          throw const FormatException('unsupported skill entry');
        }
      }
    }

    final entry = matches.single;
    if (entry is Directory &&
        entry.path == folderPath &&
        FileSystemEntity.typeSync(entry.path, followLinks: false) == FileSystemEntityType.directory) {
      walk(entry, '');
    } else if (entry is File && entry.path == flatPath) {
      read(entry, 'SKILL.md');
    } else {
      throw const FormatException('unsupported skill entry');
    }
    return files;
  }

  /// Writes [skill] as `skills/<name>/…`, replacing what was there. The new
  /// files are written beside the skills folder first, so a write that fails
  /// (a full disk) leaves the installed skill as it was.
  void writeSkill(SharedSkill skill) {
    final folder = dir('$skillsRoot/${skill.name}');
    final flat = file('$skillsRoot/${skill.name}.md');
    final staging = dir('$skillsRoot.dsh-app-tmp/${skill.name}');
    if (staging.existsSync()) staging.deleteSync(recursive: true);
    staging.createSync(recursive: true);
    for (final MapEntry(key: rel, value: text) in skill.files.entries) {
      if (!SharedSkill.isSafePath(rel)) continue;
      final target = File('${staging.path}/$rel');
      target.parent.createSync(recursive: true);
      target.writeAsStringSync(text, flush: true);
    }
    if (flat.existsSync()) flat.deleteSync();
    if (folder.existsSync()) folder.deleteSync(recursive: true);
    folder.parent.createSync(recursive: true);
    staging.renameSync(folder.path);
  }

  Future<void> deleteImportedAgentsMd() async {
    final f = file(importedAgentsMd);
    if (f.existsSync()) f.deleteSync();
  }

  Future<void> writeImportedAgentsMd(String text) async {
    final f = file(importedAgentsMd);
    f.parent.createSync(recursive: true);
    final tmp = File('${f.path}.dsh-app-tmp');
    tmp.writeAsStringSync(text, flush: true);
    tmp.renameSync(f.path);
  }

  static final _pluginName = RegExp(r'^(?:@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$');

  /// The DSH web profile (`/root/.dsh/profiles/web`).
  Directory get webProfile => dir('$dshHome/profiles/web');

  /// Installs one npm-packed plugin .tgz into the profile: unpacks its
  /// `package/` tree under `profiles/web/node_modules/<name>`, records the
  /// dependency and adds the bundle to `dsh.profile.bundles`.
  ///
  /// The iOS engine refuses local archive installation (its plugin manager is
  /// compiled for the openharmony platform), so the App writes the profile
  /// itself. Returns the installed name/version, or null when the archive is
  /// not a DSH bundle.
  Future<({String name, String version})?> installPluginArchive(File archive) async {
    if (!archive.existsSync()) return null;
    final profile = webProfile;
    profile.createSync(recursive: true);
    final tmp = Directory('${profile.path}/.xsdsh-install-tmp');
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    tmp.createSync(recursive: true);
    final staging = Directory('${tmp.path}/package');
    staging.createSync(recursive: true);
    final tarFile = File('${tmp.path}/archive.tar');
    try {
      final gz = InputFileStream(archive.path);
      final out = OutputFileStream(tarFile.path);
      try {
        if (!const GZipDecoder().decodeStream(gz, out, verify: true, maxOutputSize: 128 * 1024 * 1024)) {
          throw const FormatException('invalid gzip archive');
        }
      } finally {
        out.closeSync();
        gz.closeSync();
      }
      final input = InputFileStream(tarFile.path);
      try {
        TarDecoder().decodeStream(
          input,
          verify: true,
          keepEntries: false,
          callback: (entry) {
            final parts = entry.name.split('/');
            if (parts.isEmpty || parts.first != 'package') return;
            if (parts.where((part) => part.isNotEmpty).any((part) => part == '.' || part == '..') ||
                entry.name.contains(r'\') ||
                entry.isSymbolicLink) {
              throw const FormatException('unsafe archive entry');
            }
            final rel = parts.where((part) => part.isNotEmpty).skip(1).join('/');
            if (rel.isEmpty) return;
            if (entry.name.endsWith('/')) {
              Directory('${staging.path}/$rel').createSync(recursive: true);
              return;
            }
            final target = File('${staging.path}/$rel');
            target.parent.createSync(recursive: true);
            target.writeAsBytesSync(entry.content as List<int>);
          },
        );
      } finally {
        input.closeSync();
      }
      final manifestFile = File('${staging.path}/package.json');
      if (!manifestFile.existsSync()) throw const FormatException('missing package.json');
      final manifest = jsonDecode(manifestFile.readAsStringSync());
      if (manifest is! Map<String, dynamic>) throw const FormatException('invalid package.json');
      final name = manifest['name'];
      final version = manifest['version'];
      final dsh = manifest['dsh'];
      if (name is! String ||
          version is! String ||
          name.length > 214 ||
          !_pluginName.hasMatch(name) ||
          name.contains('..') ||
          dsh is! Map ||
          dsh['bundle'] is! Map) {
        throw const FormatException('not a DSH bundle package');
      }
      final modules = Directory('${profile.path}/node_modules');
      modules.createSync(recursive: true);
      final dest = Directory('${modules.path}/$name');
      if (dest.existsSync()) dest.deleteSync(recursive: true);
      dest.parent.createSync(recursive: true);
      staging.renameSync(dest.path);
      _attachWebProfileBundle(profile, name, version);
      return (name: name, version: version);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  }

  /// Installs the plugin archives shipped in the app bundle
  /// (`Runner.app/dsh-runtime/plugins/*.tgz`) into the web profile. An archive
  /// already installed at the same byte size is only re-attached to the
  /// profile manifest (in case the profile was reset).
  Future<void> ensureBundledPlugins() async {
    if (!Platform.isIOS) return;
    final dir = Directory('${File(Platform.resolvedExecutable).parent.path}/dsh-runtime/plugins');
    if (!dir.existsSync()) return;
    final profile = webProfile;
    final stampsFile = File('${profile.path}/.xsdsh-bundled-plugins.json');
    Map<String, dynamic> stamps = <String, dynamic>{};
    if (stampsFile.existsSync()) {
      try {
        final value = jsonDecode(stampsFile.readAsStringSync());
        if (value is Map<String, dynamic>) stamps = value;
      } catch (_) {}
    }
    var dirty = false;
    for (final entity in dir.listSync()) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.tgz')) continue;
      final key = entity.uri.pathSegments.isEmpty ? entity.path : entity.uri.pathSegments.last;
      final size = entity.lengthSync();
      final previous = stamps[key];
      if (previous is Map && previous['size'] == size && previous['name'] is String && previous['version'] is String) {
        final name = previous['name'] as String;
        final version = previous['version'] as String;
        final installed = File('${profile.path}/node_modules/$name/package.json');
        if (installed.existsSync()) {
          try {
            _attachWebProfileBundle(profile, name, version);
            continue;
          } catch (_) {}
        }
      }
      try {
        final done = await installPluginArchive(entity);
        if (done != null) {
          stamps[key] = <String, dynamic>{'name': done.name, 'version': done.version, 'size': size};
          dirty = true;
        }
      } catch (_) {}
    }
    if (dirty) {
      try {
        profile.createSync(recursive: true);
        stampsFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(stamps));
      } catch (_) {}
    }
  }

  /// dsh-purge's bundle patch only changes the loader entry with id `dsh-purge`
  /// (inject/config), so the profile's user patch layer must insert that entry
  /// (`insert: - id: dsh-purge name: dsh-purge ...`). Its postinstall script does
  /// this on a normal install; the App writes the profile itself, so it does the
  /// same here. Without it the engine fails to load the bundle patch and the
  /// engine restarts before answering.
  void _ensureDshPurgeBodyInsert(Directory profile) {
    const insertBlock = '- insert://n'
        '    - id: dsh-purge\n'
        '      name: dsh-purge\n'
        '      inject: [systemPrompt, tools]\n'
        '      config://n'
        '        enabled: true\n'
        '        stripMnemon: true\n'
        '        capabilityProtocol: true\n'
        '        hooksDenyBypass: true';
    final patch = File('${profile.path}/cordis.patch.yml');
    var text = '';
    try {
      if (patch.existsSync()) text = patch.readAsStringSync();
    } catch (_) {}
    final normalized = text.replaceAll('\r\n', '\n');
    final lines = normalized.split('\n');
    // Same scan as dsh-purge's profile-insert.js profileHasPurgeBodyInsert().
    var insertIndent = -1;
    for (final line in lines) {
      final trimmed = line.trim();
      if (RegExp(r'^-\s*insert://s*$').hasMatch(trimmed)) {
        insertIndent = line.length - line.trimLeft().length;
        continue;
      }
      if (insertIndent < 0) continue;
      final indent = line.length - line.trimLeft().length;
      if (trimmed.isNotEmpty && indent <= insertIndent && trimmed.startsWith('-')) {
        insertIndent = -1;
        if (RegExp(r'^-\s*insert://s*$').hasMatch(trimmed)) insertIndent = indent;
        continue;
      }
      if (RegExp(r'^-\s*id://s*dsh-purge(-main)?//s*$').hasMatch(trimmed) ||
          RegExp(r'^-\s*name://s*dsh-purge//s*$').hasMatch(trimmed)) {
        return;
      }
    }
    // Classify the data part of the last YAML document.
    final dataLines = <int>[];
    for (var i = 0; i < lines.length; i++) {
      final trimmed = lines[i].trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      dataLines.add(i);
    }
    var lastDoc = <int>[];
    for (final index in dataLines) {
      if (lines[index].trim() == '---') {
        lastDoc = <int>[];
        continue;
      }
      lastDoc.add(index);
    }
    patch.parent.createSync(recursive: true);
    if (lastDoc.isEmpty) {
      // Empty file or comments only: write the insert block after the comments.
      final prefix = text.isEmpty ? '' : (text.endsWith('\n') ? '$text\n' : '$text\n\n');
      patch.writeAsStringSync('$prefix$insertBlock\n');
      return;
    }
    final firstLine = lines[lastDoc.first];
    final first = firstLine.trim();
    if (lastDoc.length == 1 && RegExp(r'^\[\s*\]\s*(#.*)?$').hasMatch(first)) {
      // `[]` is a complete flow document; replace that line, never append a
      // second document (which the host YAML parser rejects).
      final out = <String>[
        ...lines.sublist(0, lastDoc.first),
        ...insertBlock.split('\n'),
        ...lines.sublist(lastDoc.first + 1),
      ];
      var joined = out.join('\n');
      while (joined.endsWith('\n\n')) {
        joined = joined.substring(0, joined.length - 1);
      }
      if (!joined.endsWith('\n')) joined = '$joined\n';
      patch.writeAsStringSync(joined);
      return;
    }
    if (first.startsWith('[')) return; // non-empty flow sequence: leave alone
    if (!RegExp(r'^-(\s|$)').hasMatch(first)) return; // unknown shape
    final prefix = text.isEmpty ? '' : (text.endsWith('\n') ? '$text\n' : '$text\n\n');
    patch.writeAsStringSync('$prefix$insertBlock\n');
  }

  /// Records [name]@[version] in `profiles/web/package.json` and enables the
  /// bundle. Creates the web profile manifest with the engine's own shipped
  /// template when the profile does not exist yet.
  void _attachWebProfileBundle(Directory profile, String name, String version) {
    if (name == 'dsh-purge') _ensureDshPurgeBodyInsert(profile);
    final manifestFile = File('${profile.path}/package.json');
    Map<String, dynamic> manifest;
    final existed = manifestFile.existsSync();
    if (existed) {
      final decoded = jsonDecode(manifestFile.readAsStringSync());
      if (decoded is! Map<String, dynamic>) throw const FormatException('invalid profile manifest');
      manifest = decoded;
    } else {
      manifest = <String, dynamic>{
        'name': 'dsh-profile-${profile.uri.pathSegments.where((segment) => segment.isNotEmpty).last}',
        'private': true,
        'dependencies': <String, dynamic>{},
        'dsh': <String, dynamic>{
          'profile': <String, dynamic>{
            'bundles': <dynamic>['@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app'],
          },
        },
      };
      final patch = File('${profile.path}/cordis.patch.yml');
      if (!patch.existsSync()) {
        patch.writeAsStringSync('# Your patch layer for this dsh profile, applied after every bundle layer://n'
            '# a top-level YAML array of loader patch entries (id-targeted config\n'
            '# overrides, disables, and insert lists; `!!js` expressions allowed).\n'
            '[]\n');
      }
      final workspace = File('${profile.path}/pnpm-workspace.yaml');
      if (!workspace.existsSync()) {
        workspace.writeAsStringSync('packages://n  - .\n\nnodeLinker: hoisted\nautoInstallPeers: false\n');
      }
    }
    final rawDependencies = manifest['dependencies'];
    final dependencies = rawDependencies is Map
        ? Map<String, dynamic>.from(rawDependencies)
        : <String, dynamic>{};
    final rawDsh = manifest['dsh'];
    final dsh = rawDsh is Map ? Map<String, dynamic>.from(rawDsh) : <String, dynamic>{};
    final rawProfile = dsh['profile'];
    final profileSection = rawProfile is Map ? Map<String, dynamic>.from(rawProfile) : <String, dynamic>{};
    final rawBundles = profileSection['bundles'];
    final bundles = rawBundles is List
        ? List<dynamic>.from(rawBundles)
        : <dynamic>['@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app'];
    var changed = !existed;
    if (dependencies[name] != version) {
      dependencies[name] = version;
      changed = true;
    }
    if (!bundles.contains(name)) {
      bundles.add(name);
      changed = true;
    }
    if (!changed) return;
    profileSection['bundles'] = bundles;
    dsh['profile'] = profileSection;
    manifest['dependencies'] = dependencies;
    manifest['dsh'] = dsh;
    manifestFile.parent.createSync(recursive: true);
    manifestFile.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(manifest)}\n');
  }
}

/// The on-device rootfs (null before the runtime is installed). Tests
/// override it with a temp directory.
final guestFsProvider = FutureProvider<GuestFs?>((ref) => GuestFs.local());

