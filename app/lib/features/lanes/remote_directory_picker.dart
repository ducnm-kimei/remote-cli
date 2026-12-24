import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;

import '../../core/opencode/bootstrap.dart' show shellQuote;
import '../../core/ssh/ssh_connector.dart';

// Run globs under sh even when the user's login shell is zsh. NUL separates
// names containing spaces, quotes or newlines. Only list one level per tap.
const _listScript = r'''
dir=${1:-"$HOME"}
case "$dir" in /*) ;; *) exit 1 ;; esac
cd "$dir" && [ -r . ] && [ -x . ] || exit 1
printf '\0%s\0' "$dir"
for item in ./* ./.[!.]* ./..?*; do
  [ -d "$item" ] && printf '%s\0' "${item#./}"
done
exit 0
''';

typedef _Listing = ({String path, List<String> names});

Future<_Listing> _list(RemoteExecutor? ssh, String? path) async {
  if (ssh == null) throw StateError('SSH');
  final result = await ssh.exec(
    'sh -c ${shellQuote(_listScript)} sh ${shellQuote(path ?? '')}',
  );
  final fields = result.stdout.split('\x00');
  if (result.exitCode != 0 ||
      fields.length < 3 ||
      !fields[1].startsWith('/') ||
      fields.last.isNotEmpty) {
    throw const FormatException();
  }
  final names = fields.sublist(2, fields.length - 1)
    ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  return (path: fields[1], names: names);
}

class RemoteDirectoryPicker extends StatefulWidget {
  const RemoteDirectoryPicker({
    super.key,
    required this.initialPath,
    required this.executor,
  });

  final String? initialPath;
  final RemoteExecutor? Function() executor;

  @override
  State<RemoteDirectoryPicker> createState() => _RemoteDirectoryPickerState();
}

class _RemoteDirectoryPickerState extends State<RemoteDirectoryPicker> {
  late final _input = TextEditingController(text: widget.initialPath);
  late Future<_Listing> _listing;
  String? _requested;
  bool _hidden = false;
  String? _selected;

  @override
  void initState() {
    super.initState();
    _listing = _list(widget.executor(), null);
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _open(String? path) {
    FocusScope.of(context).unfocus();
    setState(() {
      _requested = path;
      final previous = _input.text;
      final listing = _list(widget.executor(), path);
      _listing = listing;
      listing.then((data) {
        if (mounted &&
            identical(_listing, listing) &&
            _input.text == previous) {
          _select(data.path);
        }
      }, onError: (Object _) {});
    });
  }

  void _select(String path) {
    _selected = path;
    _input.text = path;
  }

  void _confirm() {
    final value = _selected ?? _input.text.trim();
    if (value.isNotEmpty) Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) => CupertinoPageScaffold(
    navigationBar: CupertinoNavigationBar(
      leading: CupertinoButton(
        padding: EdgeInsets.zero,
        onPressed: () => Navigator.pop(context),
        child: const Text('Huỷ'),
      ),
      middle: const Text('Chọn thư mục'),
      trailing: CupertinoButton(
        padding: EdgeInsets.zero,
        onPressed: _confirm,
        child: const Text('Chọn'),
      ),
    ),
    child: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: CupertinoTextField(
              key: const ValueKey('project-directory'),
              controller: _input,
              placeholder: '/đường/dẫn/project',
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => _selected = null,
              onSubmitted: (value) => _open(value.trim()),
              padding: const EdgeInsets.all(12),
            ),
          ),
          Wrap(
            alignment: WrapAlignment.spaceEvenly,
            children: [
              CupertinoButton(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                onPressed: () => _open(null),
                child: const Text('Cá nhân'),
              ),
              CupertinoButton(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                onPressed: () => _open('/'),
                child: const Text('Gốc /'),
              ),
              CupertinoButton(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                onPressed: () => setState(() => _hidden = !_hidden),
                child: Text(_hidden ? 'Ẩn mục ẩn' : 'Hiện mục ẩn'),
              ),
            ],
          ),
          Expanded(
            child: FutureBuilder<_Listing>(
              future: _listing,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CupertinoActivityIndicator());
                }
                final data = snapshot.data;
                if (data == null) {
                  return Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.executor() == null
                              ? 'Chưa kết nối SSH.'
                              : 'Không đọc được thư mục trên server.',
                        ),
                        CupertinoButton(
                          onPressed: () => _open(_requested),
                          child: const Text('Thử lại'),
                        ),
                      ],
                    ),
                  );
                }
                return _tree(data);
              },
            ),
          ),
        ],
      ),
    ),
  );

  Widget _tree(_Listing data) {
    final paths = ['/'];
    for (final part in data.path.split('/').where((s) => s.isNotEmpty)) {
      paths.add(paths.last == '/' ? '/$part' : '${paths.last}/$part');
    }
    final names = data.names
        .where((s) => _hidden || !s.startsWith('.'))
        .toList();
    return ListView.builder(
      key: ValueKey(data.path),
      padding: const EdgeInsets.only(bottom: 16),
      itemCount: paths.length + (names.isEmpty ? 1 : names.length),
      itemBuilder: (context, index) {
        final child = index >= paths.length;
        if (child && names.isEmpty) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Text('Không có thư mục con hiển thị.'),
            ),
          );
        }
        final current = index == paths.length - 1;
        final name = child
            ? names[index - paths.length]
            : index == 0
            ? '/'
            : paths[index].split('/').last;
        final path = child
            ? (paths.last == '/' ? '/$name' : '${paths.last}/$name')
            : paths[index];
        return CupertinoButton(
          padding: EdgeInsets.fromLTRB(
            12 + index.clamp(0, paths.length.clamp(0, 5)) * 14.0,
            10,
            16,
            10,
          ),
          onPressed: () {
            _select(path);
            if (!current) _open(path);
          },
          child: Row(
            children: [
              Icon(child ? Icons.chevron_right : Icons.expand_more, size: 20),
              const SizedBox(width: 4),
              Icon(child ? Icons.folder : Icons.folder_open, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  name,
                  style: TextStyle(
                    color: CupertinoColors.label.resolveFrom(context),
                    fontWeight: current ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
