import 'package:lotti/classes/ai/ai_config.dart';
import 'package:lotti/classes/ai/skill_assignment.dart';
import 'package:lotti/features/ai/repository/ai_config_repository.dart';
import 'package:lotti/features/ai/skills/built_in_skills.dart';
import 'package:lotti/services/domain_logging.dart';

/// NVIDIA API key baked in at build time with
/// `--dart-define=NVIDIA_API_KEY=...`. Empty when the build did not pass one,
/// in which case nothing below does anything.
const String kNvidiaApiKey = String.fromEnvironment('NVIDIA_API_KEY');

/// Whether this build ships the built-in NVIDIA provider.
bool get hasBuiltInNvidia => kNvidiaApiKey.trim().isNotEmpty;

/// Fixed ids so the built-in NVIDIA setup is created exactly once.
const nvidiaBuiltInProviderId = 'nvidia-builtin-provider-001';
const nvidiaBuiltInModelId = 'nvidia-builtin-model-nemotron-001';
const nvidiaBuiltInProfileId = 'profile-nvidia-builtin-001';

const nvidiaBuiltInBaseUrl = 'https://integrate.api.nvidia.com/v1';
const nvidiaBuiltInProviderModelId = 'nvidia/nemotron-3.5-lightning-30b-a3b';

const _logSubDomain = 'NvidiaBuiltInSeeding';

Future<void>? _nvidiaSeedingInFlight;

/// Seeds the built-in NVIDIA provider, its Nemotron model and an inference
/// profile using it, and makes that profile the device default when no
/// default has been chosen yet.
///
/// Idempotent and seed-on-create only: each row is written only when no row
/// with its fixed id exists (deleted rows count as existing, so a user's
/// deletion sticks). The default profile is only set when this run created
/// the profile and no default is chosen, so a later user choice is never
/// overridden. Concurrent callers share one run.
Future<void> seedNvidiaBuiltInDefaults({
  required AiConfigRepository repository,
  required DomainLogger domainLogger,
}) {
  if (!hasBuiltInNvidia) return Future<void>.value();
  return _nvidiaSeedingInFlight ??= _seed(
    repository: repository,
    domainLogger: domainLogger,
  ).whenComplete(() => _nvidiaSeedingInFlight = null);
}

Future<bool> _exists(AiConfigRepository repository, String id) async {
  final existing = await repository.getConfigById(id, includeDeleted: true);
  if (existing != null) return true;
  // A hard-deleted row leaves only its version stamp behind.
  return await repository.versionStamp(id) != null;
}

Future<void> _seed({
  required AiConfigRepository repository,
  required DomainLogger domainLogger,
}) async {
  try {
    final now = DateTime.now();

    if (!await _exists(repository, nvidiaBuiltInProviderId)) {
      await repository.saveConfig(
        AiConfigInferenceProvider(
          id: nvidiaBuiltInProviderId,
          baseUrl: nvidiaBuiltInBaseUrl,
          apiKey: kNvidiaApiKey.trim(),
          name: 'NVIDIA',
          createdAt: now,
          inferenceProviderType: InferenceProviderType.genericOpenAi,
          description: 'Built-in NVIDIA API (OpenAI-compatible)',
        ),
      );
    }

    if (!await _exists(repository, nvidiaBuiltInModelId)) {
      await repository.saveConfig(
        AiConfigModel(
          id: nvidiaBuiltInModelId,
          name: 'Nemotron 3.5 Lightning 30B A3B',
          providerModelId: nvidiaBuiltInProviderModelId,
          inferenceProviderId: nvidiaBuiltInProviderId,
          createdAt: now,
          inputModalities: const [Modality.text],
          outputModalities: const [Modality.text],
          isReasoningModel: true,
          supportsFunctionCalling: true,
          publisher: 'NVIDIA',
          description: 'NVIDIA Nemotron reasoning model with tool calling',
        ),
      );
    }

    var profileCreated = false;
    if (!await _exists(repository, nvidiaBuiltInProfileId)) {
      await repository.saveConfig(
        AiConfigInferenceProfile(
          id: nvidiaBuiltInProfileId,
          name: 'NVIDIA Nemotron',
          description:
              'Built-in default: NVIDIA Nemotron for thinking, chat and '
              'agents. Transcription stays on-device; pick a downloaded '
              'Whisper model in the transcription slot to enable it.',
          createdAt: now,
          thinkingModelId: nvidiaBuiltInModelId,
          chatModelId: nvidiaBuiltInModelId,
          thinkingHighEndModelId: nvidiaBuiltInModelId,
          audioPostProcessingModelId: nvidiaBuiltInModelId,
          skillAssignments: const [
            // Inert until a transcription model (e.g. on-device Whisper) is
            // put in the profile's transcription slot.
            SkillAssignment(skillId: skillTranscribeContextId, automate: true),
            SkillAssignment(skillId: skillAudioSummaryId, automate: true),
          ],
        ),
      );
      profileCreated = true;
    }

    if (profileCreated && await repository.getDefaultProfileId() == null) {
      await repository.setDefaultProfileId(nvidiaBuiltInProfileId);
    }

    if (profileCreated) {
      domainLogger.log(
        LogDomain.ai,
        'Seeded built-in NVIDIA provider and default profile',
        subDomain: _logSubDomain,
      );
    }
  } catch (error, stackTrace) {
    domainLogger.error(
      LogDomain.ai,
      error,
      stackTrace: stackTrace,
      subDomain: _logSubDomain,
      message: 'Failed to seed built-in NVIDIA provider',
    );
  }
}
