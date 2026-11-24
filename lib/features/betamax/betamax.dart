/// Barrel exports for the Musify_MU 1:1 Spotify Betamax Core Engine & ContextPlayer Coordinator.
library;

// Domain exceptions
export 'domain/exceptions/betamax_error_code.dart';
export 'domain/exceptions/betamax_exception.dart';

// Domain models
export 'domain/models/audio_format.dart';
export 'domain/models/betamax_config.dart';
export 'domain/models/exo_playback_state.dart';
export 'domain/models/play_options.dart';
export 'domain/models/playable.dart';
export 'domain/models/playback_source.dart';
export 'domain/models/subtitle.dart';
export 'domain/models/subtitle_cue.dart';
export 'domain/models/video_bitrate.dart';
export 'domain/models/video_disabling_reason.dart';
export 'domain/models/video_format.dart';
export 'domain/models/video_surface_configuration.dart';
export 'domain/models/video_surface_priority.dart';
export 'domain/models/video_surface_scale_type.dart';

// Data: manifest
export 'data/manifest/audio_profile.dart';
export 'data/manifest/encryption_info.dart';
export 'data/manifest/legacy_profile.dart';
export 'data/manifest/manifest_content.dart';
export 'data/manifest/resolved_media_plan.dart';
export 'data/manifest/seek_panel_variant.dart';
export 'data/manifest/spotify_json_manifest.dart';
export 'data/manifest/spotify_manifest_client.dart';
export 'data/manifest/spotify_manifest_parser.dart';
export 'data/manifest/subtitle_variant.dart';
export 'data/manifest/video_profile.dart';

// Data: seekframe
export 'data/seekframe/seek_frame_model.dart';
export 'data/seekframe/seek_frame_resolver.dart';

// Data: platform bridges
export 'data/platform/betamax_orientation_bridge.dart';
export 'data/platform/betamax_pip_bridge.dart';
export 'data/platform/betamax_platform_bridge.dart';
export 'data/platform/betamax_platform_event.dart';

// Data: coordinator FFI gateway & wire models
export 'data/coordinator/ffi_video_player_cosmos_gateway.dart';
export 'data/coordinator/models/video_player_advance_reason.dart';
export 'data/coordinator/models/video_player_command.dart';
export 'data/coordinator/models/video_player_error.dart';
export 'data/coordinator/models/video_player_state.dart';

// Application: adapters
export 'application/adapters/betamax_canvas_engine_adapter.dart';

// Application: surface management
export 'application/surface/video_surface_entry.dart';
export 'application/surface/video_surface_manager.dart';

// Application: player & session
export 'application/player/betamax_player.dart';
export 'application/player/betamax_player_factory.dart';
export 'application/player/betamax_player_pool.dart';
export 'application/player/playback_listener.dart';
export 'application/player/playback_session.dart';
export 'application/player/qos_heartbeat_reporter.dart';

// Application: ContextPlayer coordinator
export 'application/coordinator/context_player_video_coordinator.dart';
export 'application/coordinator/serialized_cosmos_sender.dart';
export 'application/coordinator/stop_position_tracker.dart';
export 'application/coordinator/video_disabling_controller.dart';
export 'application/coordinator/video_marker_tracker.dart';
export 'application/coordinator/video_player_cosmos_gateway.dart';

// Presentation: video UI surfaces, overlays & controls
export 'presentation/betamax_presentation.dart';
