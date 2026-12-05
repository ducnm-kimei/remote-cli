import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/opencode/chat_models.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/opencode/onboarding_models.dart';
import '../../ui/widgets/picker_sheet.dart';
import '../lanes/lanes_controller.dart';
import '../onboarding/model_picker_content.dart';
import '../onboarding/model_provider_screen.dart';

Future<ChatModel?> showChatModelPicker({
  required BuildContext context,
  required String serverId,
  required List<ChatModel> models,
  required ChatModel? selected,
  String? sessionId,
}) => showAppSheet<ChatModel>(
  context: context,
  builder: (_) => _ChatModelPicker(
    serverId: serverId,
    models: models,
    selected: selected,
    sessionId: sessionId,
  ),
);

class _ChatModelPicker extends ConsumerStatefulWidget {
  const _ChatModelPicker({
    required this.serverId,
    required this.models,
    required this.selected,
    this.sessionId,
  });

  final String serverId;
  final String? sessionId;
  final List<ChatModel> models;
  final ChatModel? selected;

  @override
  ConsumerState<_ChatModelPicker> createState() => _ChatModelPickerState();
}

class _ChatModelPickerState extends ConsumerState<_ChatModelPicker> {
  ProviderCatalog? _catalog;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final client = sessionClient(
        ref.read(laneClientProvider(widget.serverId)),
        widget.sessionId ?? '',
      );
      if (client?.supportsProviderLogin != true) return;
      final catalog = await client!.providerCatalog();
      if (mounted) setState(() => _catalog = catalog);
    } catch (_) {
      // Chat options remain usable if the provider catalog is unavailable.
    }
  }

  Future<void> _setup(ModelSetupAction action) async {
    await Navigator.of(context).push<void>(
      CupertinoPageRoute(
        builder: (_) => ModelProviderScreen(
          serverId: widget.serverId,
          initialAction: action,
        ),
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final models = <String, ModelPickerItem>{};
    for (final model in [?widget.selected, ...widget.models]) {
      models[model.id] = ModelPickerItem(
        model: model,
        providerName: model.providerId,
      );
    }
    for (final provider
        in _catalog?.connectedProviders ?? <ProviderCatalogEntry>[]) {
      for (final model in provider.models.values) {
        final chatModel = ChatModel(
          providerId: provider.id,
          modelId: model.id,
          name: model.name,
        );
        models[chatModel.id] = ModelPickerItem(
          model: chatModel,
          providerName: provider.name,
          free: model.isFree,
        );
      }
    }
    return AppSheet(
      title: 'Chọn model',
      child: ModelPickerContent(
        providerLogin:
            sessionClient(
              ref.watch(laneClientProvider(widget.serverId)),
              widget.sessionId ?? '',
            )?.supportsProviderLogin ??
            true,
        models: models.values.toList(),
        selectedId: widget.selected?.id,
        onSelect: (model) => Navigator.pop(context, model),
        onSetup: _setup,
      ),
    );
  }
}
