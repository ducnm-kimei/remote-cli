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

const _effortOrder = <String, int>{
  'minimal': 0,
  'low': 1,
  'medium': 2,
  'high': 3,
  'xhigh': 4,
  'max': 5,
};

final _parenSuffixPattern = RegExp(r'^(.*\S)\s*\(([^()]+)\)\s*$');
final _idEffortSuffixPattern = RegExp(
  r'^(.*)-(minimal|low|medium|high|xhigh|max)$',
  caseSensitive: false,
);

/// Splits a model display name (e.g. `Gemini 4 Neon (High)`) into its base name
/// and optional level/effort suffix (`High`).
({String baseName, String? level}) splitModelVariant(ChatModel model) {
  final rawName = model.name?.trim();
  if (rawName != null && rawName.isNotEmpty) {
    final match = _parenSuffixPattern.firstMatch(rawName);
    if (match != null) {
      return (baseName: match.group(1)!.trim(), level: match.group(2)!.trim());
    }
    return (baseName: rawName, level: null);
  }
  final idMatch = _idEffortSuffixPattern.firstMatch(model.modelId.trim());
  if (idMatch != null) {
    final rawLevel = idMatch.group(2)!.toLowerCase();
    final level = rawLevel == 'xhigh'
        ? 'XHigh'
        : '${rawLevel[0].toUpperCase()}${rawLevel.substring(1)}';
    return (baseName: idMatch.group(1)!, level: level);
  }
  return (baseName: model.modelId, level: null);
}

class ModelLevelOption {
  const ModelLevelOption({required this.level, required this.model});

  final String level;
  final ChatModel model;
}

class ModelVariantGroup {
  const ModelVariantGroup({
    required this.providerId,
    required this.baseName,
    required this.levels,
  });

  final String providerId;
  final String baseName;
  final List<ModelLevelOption> levels;

  String? levelOf(ChatModel? model) {
    if (model == null) return null;
    for (final option in levels) {
      if (option.model.id == model.id) return option.level;
    }
    return null;
  }

  /// Picks the variant matching [preferredLevel] (case-insensitive), falling
  /// back to Medium -> High -> first variant.
  ChatModel pickVariant({String? preferredLevel}) {
    if (preferredLevel != null) {
      final want = preferredLevel.toLowerCase();
      for (final option in levels) {
        if (option.level.toLowerCase() == want) return option.model;
      }
    }
    for (final fallback in const ['medium', 'high']) {
      for (final option in levels) {
        if (option.level.toLowerCase() == fallback) return option.model;
      }
    }
    return levels.first.model;
  }
}

/// Groups models that share `(providerId, baseName)` with >= 2 variant levels.
List<ModelVariantGroup> groupModelsByBase(List<ChatModel> models) {
  final order = <String>[];
  final buckets =
      <
        String,
        ({String providerId, String baseName, List<ModelLevelOption> levels})
      >{};
  for (final model in models) {
    final parsed = splitModelVariant(model);
    if (parsed.level == null) continue;
    final key = '${model.providerId}\u0000${parsed.baseName.toLowerCase()}';
    final bucket = buckets.putIfAbsent(key, () {
      order.add(key);
      return (
        providerId: model.providerId,
        baseName: parsed.baseName,
        levels: <ModelLevelOption>[],
      );
    });
    if (!bucket.levels.any((e) => e.model.id == model.id)) {
      bucket.levels.add(ModelLevelOption(level: parsed.level!, model: model));
    }
  }
  final groups = <ModelVariantGroup>[];
  for (final key in order) {
    final bucket = buckets[key]!;
    if (bucket.levels.length < 2) continue;
    final sorted = [...bucket.levels];
    final allKnownEffort = sorted.every(
      (e) => _effortOrder.containsKey(e.level.toLowerCase()),
    );
    if (allKnownEffort) {
      sorted.sort(
        (a, b) => (_effortOrder[a.level.toLowerCase()] ?? 99).compareTo(
          _effortOrder[b.level.toLowerCase()] ?? 99,
        ),
      );
    }
    groups.add(
      ModelVariantGroup(
        providerId: bucket.providerId,
        baseName: bucket.baseName,
        levels: sorted,
      ),
    );
  }
  return groups;
}

/// Returns the multi-level [ModelVariantGroup] containing [selected], or null
/// when [selected] has no sibling levels.
ModelVariantGroup? findModelVariantGroup(
  List<ChatModel> models,
  ChatModel? selected,
) {
  if (selected == null) return null;
  final all = [selected, ...models];
  for (final group in groupModelsByBase(all)) {
    if (group.levels.any((option) => option.model.id == selected.id)) {
      return group;
    }
  }
  return null;
}

String? _levelDescription(String level) => switch (level.toLowerCase()) {
  'minimal' => 'Tối thiểu — phản hồi nhanh nhất',
  'low' => 'Thấp — nhanh, tiết kiệm',
  'medium' => 'Trung bình — cân bằng tốc độ & chất lượng',
  'high' => 'Cao — suy luận sâu hơn',
  'xhigh' => 'Rất cao — suy luận tối đa',
  'max' => 'Tối đa — suy luận sâu nhất',
  _ => null,
};

Future<ChatModel?> showModelLevelPicker({
  required BuildContext context,
  required ModelVariantGroup group,
  required ChatModel? selected,
}) => showAppSheet<ChatModel>(
  context: context,
  builder: (_) => AppSheet(
    title: 'Chọn mức độ',
    child: PickerList<ChatModel>(
      items: [
        for (final option in group.levels)
          PickerSheetItem(
            id: option.model.id,
            title: option.level,
            subtitle: _levelDescription(option.level) ?? option.model.modelId,
            value: option.model,
          ),
      ],
      selectedId: selected?.id,
      onSelected: (model) => Navigator.pop(context, model),
      itemKeyPrefix: 'model-level-',
    ),
  ),
);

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
    final allModels = <String, ModelPickerItem>{};
    for (final model in [?widget.selected, ...widget.models]) {
      allModels[model.id] = ModelPickerItem(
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
        allModels[chatModel.id] = ModelPickerItem(
          model: chatModel,
          providerName: provider.name,
          free: model.isFree,
        );
      }
    }
    final rawItems = allModels.values.toList();
    final variantGroups = groupModelsByBase([
      for (final item in rawItems) item.model,
    ]);
    final groupedByModelId = <String, ModelVariantGroup>{};
    for (final group in variantGroups) {
      for (final option in group.levels) {
        groupedByModelId[option.model.id] = group;
      }
    }
    final preferredLevel = widget.selected == null
        ? null
        : groupedByModelId[widget.selected!.id]?.levelOf(widget.selected);
    final displayItems = <ModelPickerItem>[];
    final seenGroups = <ModelVariantGroup>{};
    String? effectiveSelectedId = widget.selected?.id;
    for (final item in rawItems) {
      final group = groupedByModelId[item.model.id];
      if (group == null) {
        displayItems.add(item);
        continue;
      }
      if (!seenGroups.add(group)) continue;
      final representative =
          group.levels.any((e) => e.model.id == widget.selected?.id)
          ? widget.selected!
          : group.pickVariant(preferredLevel: preferredLevel);
      if (group.levels.any((e) => e.model.id == widget.selected?.id)) {
        effectiveSelectedId = representative.id;
      }
      displayItems.add(
        ModelPickerItem(
          model: ChatModel(
            providerId: representative.providerId,
            modelId: representative.modelId,
            name: group.baseName,
            imageInput: representative.imageInput,
          ),
          providerName: item.providerName,
          free: item.free,
        ),
      );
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
        models: displayItems,
        selectedId: effectiveSelectedId,
        onSelect: (model) {
          final original = allModels[model.id]?.model ?? model;
          Navigator.pop(context, original);
        },
        onSetup: _setup,
      ),
    );
  }
}
