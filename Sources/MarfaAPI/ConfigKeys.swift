import Foundation

// Every setting the server's `/config` names, by its wire name.
extension ConfigKey where Value == Bool {
    public static var allowPrivateAddresses: ConfigKey<Bool> {
        ConfigKey<Bool>("allow_private_addresses")
    }
    public static var blobCleanupEnabled: ConfigKey<Bool> { ConfigKey<Bool>("blob_cleanup_enabled") }
    public static var enrichmentEnabled: ConfigKey<Bool> { ConfigKey<Bool>("enrichment_enabled") }
    public static var enrichmentOcrEnabled: ConfigKey<Bool> { ConfigKey<Bool>("enrichment_ocr_enabled") }
    public static var errorReportingEnabled: ConfigKey<Bool> { ConfigKey<Bool>("error_reporting_enabled") }
    public static var fileFetchEnabled: ConfigKey<Bool> { ConfigKey<Bool>("file_fetch_enabled") }
    public static var heartbeatEnabled: ConfigKey<Bool> { ConfigKey<Bool>("heartbeat_enabled") }
    public static var objectStorePathStyle: ConfigKey<Bool> {
        ConfigKey<Bool>("object_store_path_style")
    }
    public static var rateLimitEnabled: ConfigKey<Bool> { ConfigKey<Bool>("rate_limit_enabled") }
    public static var telemetryEnabled: ConfigKey<Bool> { ConfigKey<Bool>("telemetry_enabled") }
    public static var updateCheckEnabled: ConfigKey<Bool> { ConfigKey<Bool>("update_check_enabled") }
}

extension ConfigKey where Value == Double {
    public static var otelSampleRatio: ConfigKey<Double> { ConfigKey<Double>("otel_sample_ratio") }
}

extension ConfigKey where Value == Int {
    public static var auditRetentionDays: ConfigKey<Int> { ConfigKey<Int>("audit_retention_days") }
    public static var backupIntervalSeconds: ConfigKey<Int> { ConfigKey<Int>("backup_interval_seconds") }
    public static var blobCleanupGraceSeconds: ConfigKey<Int> { ConfigKey<Int>("blob_cleanup_grace_seconds") }
    public static var blobMinCopies: ConfigKey<Int> { ConfigKey<Int>("blob_min_copies") }
    public static var diskReserveBytes: ConfigKey<Int> { ConfigKey<Int>("disk_reserve_bytes") }
    public static var enrichmentMaxAttempts: ConfigKey<Int> { ConfigKey<Int>("enrichment_max_attempts") }
    public static var enrichmentMaxBlobBytes: ConfigKey<Int> { ConfigKey<Int>("enrichment_max_blob_bytes") }
    public static var enrichmentMaxInflatedBytes: ConfigKey<Int> { ConfigKey<Int>("enrichment_max_inflated_bytes") }
    public static var enrichmentMaxMemoryBytes: ConfigKey<Int> { ConfigKey<Int>("enrichment_max_memory_bytes") }
    public static var enrichmentMaxTextChars: ConfigKey<Int> { ConfigKey<Int>("enrichment_max_text_chars") }
    public static var eventLogRetentionDays: ConfigKey<Int> { ConfigKey<Int>("event_log_retention_days") }
    public static var eventStreamMaxViewers: ConfigKey<Int> { ConfigKey<Int>("event_stream_max_viewers") }
    public static var fileFetchMaxBytes: ConfigKey<Int> { ConfigKey<Int>("file_fetch_max_bytes") }
    public static var fileFetchTimeoutSeconds: ConfigKey<Int> { ConfigKey<Int>("file_fetch_timeout_seconds") }
    public static var grantInactivityDays: ConfigKey<Int> { ConfigKey<Int>("grant_inactivity_days") }
    public static var inboundBacklogBytes: ConfigKey<Int> { ConfigKey<Int>("inbound_backlog_bytes") }
    public static var inboundBacklogDeliveries: ConfigKey<Int> { ConfigKey<Int>("inbound_backlog_deliveries") }
    public static var inboundHandledRetentionDays: ConfigKey<Int> { ConfigKey<Int>("inbound_handled_retention_days") }
    public static var inboundInFlightBytes: ConfigKey<Int> { ConfigKey<Int>("inbound_in_flight_bytes") }
    public static var inboundMaxBytes: ConfigKey<Int> { ConfigKey<Int>("inbound_max_bytes") }
    public static var inboundPendingRetentionDays: ConfigKey<Int> { ConfigKey<Int>("inbound_pending_retention_days") }
    public static var inboundRetainedBytes: ConfigKey<Int> { ConfigKey<Int>("inbound_retained_bytes") }
    public static var inboundRetainedDeliveries: ConfigKey<Int> { ConfigKey<Int>("inbound_retained_deliveries") }
    public static var maxBulkRequestBytes: ConfigKey<Int> { ConfigKey<Int>("max_bulk_request_bytes") }
    public static var maxRequestBytes: ConfigKey<Int> { ConfigKey<Int>("max_request_bytes") }
    public static var rateLimitInboundRequests: ConfigKey<Int> { ConfigKey<Int>("rate_limit_inbound_requests") }
    public static var rateLimitKeysRequests: ConfigKey<Int> { ConfigKey<Int>("rate_limit_keys_requests") }
    public static var rateLimitRequests: ConfigKey<Int> { ConfigKey<Int>("rate_limit_requests") }
    public static var rateLimitWindowSeconds: ConfigKey<Int> { ConfigKey<Int>("rate_limit_window_seconds") }
    public static var revokedGrantRetentionDays: ConfigKey<Int> { ConfigKey<Int>("revoked_grant_retention_days") }
    public static var rowLogRetentionDays: ConfigKey<Int> { ConfigKey<Int>("row_log_retention_days") }
    public static var trashRetentionDays: ConfigKey<Int> { ConfigKey<Int>("trash_retention_days") }
    public static var unapprovedAppRetentionHours: ConfigKey<Int> { ConfigKey<Int>("unapproved_app_retention_hours") }
    public static var versionDailySnapshotDays: ConfigKey<Int> { ConfigKey<Int>("version_daily_snapshot_days") }
    public static var versionMaxVersions: ConfigKey<Int> { ConfigKey<Int>("version_max_versions") }
    public static var versionRecentDays: ConfigKey<Int> { ConfigKey<Int>("version_recent_days") }
    public static var versionWeeklySnapshotDays: ConfigKey<Int> { ConfigKey<Int>("version_weekly_snapshot_days") }
    public static var webhookBacklogBytes: ConfigKey<Int> { ConfigKey<Int>("webhook_backlog_bytes") }
    public static var webhookBacklogDeliveries: ConfigKey<Int> { ConfigKey<Int>("webhook_backlog_deliveries") }
}

extension ConfigKey where Value == String {
    public static var backupPath: ConfigKey<String> { ConfigKey<String>("backup_path") }
    public static var heartbeatUrl: ConfigKey<String> { ConfigKey<String>("heartbeat_url") }
    public static var name: ConfigKey<String> { ConfigKey<String>("name") }
    public static var objectStoreAccessKeyId: ConfigKey<String> { ConfigKey<String>("object_store_access_key_id") }
    public static var objectStoreBucket: ConfigKey<String> {
        ConfigKey<String>("object_store_bucket")
    }
    public static var objectStoreEndpoint: ConfigKey<String> {
        ConfigKey<String>("object_store_endpoint")
    }
    public static var objectStorePrefix: ConfigKey<String> {
        ConfigKey<String>("object_store_prefix")
    }
    public static var objectStoreRegion: ConfigKey<String> {
        ConfigKey<String>("object_store_region")
    }
    public static var objectStoreSecretAccessKey: ConfigKey<String> {
        ConfigKey<String>("object_store_secret_access_key")
    }
    public static var otelExporterOtlpEndpoint: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_endpoint")
    }
    public static var otelExporterOtlpHeaders: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_headers")
    }
    public static var otelExporterOtlpLogsEndpoint: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_logs_endpoint")
    }
    public static var otelExporterOtlpLogsHeaders: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_logs_headers")
    }
    public static var otelExporterOtlpMetricsEndpoint: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_metrics_endpoint")
    }
    public static var otelExporterOtlpMetricsHeaders: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_metrics_headers")
    }
    public static var otelExporterOtlpTracesEndpoint: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_traces_endpoint")
    }
    public static var otelExporterOtlpTracesHeaders: ConfigKey<String> {
        ConfigKey<String>("otel_exporter_otlp_traces_headers")
    }
    public static var otelResourceAttributes: ConfigKey<String> { ConfigKey<String>("otel_resource_attributes") }
    public static var otelServiceName: ConfigKey<String> { ConfigKey<String>("otel_service_name") }
    public static var signInAddress: ConfigKey<String> { ConfigKey<String>("sign_in_address") }
}

extension ConfigKey where Value == [String] {
    public static var addresses: ConfigKey<[String]> { ConfigKey<[String]>("addresses") }
    public static var corsOrigins: ConfigKey<[String]> { ConfigKey<[String]>("cors_origins") }
}

enum KnownSettings {
    static let secrets: Set<String> = [
        "heartbeat_url", "object_store_secret_access_key", "otel_exporter_otlp_endpoint",
        "otel_exporter_otlp_headers", "otel_exporter_otlp_logs_endpoint", "otel_exporter_otlp_logs_headers",
        "otel_exporter_otlp_metrics_endpoint", "otel_exporter_otlp_metrics_headers",
        "otel_exporter_otlp_traces_endpoint", "otel_exporter_otlp_traces_headers",
    ]

    static let needingRecentSignIn: Set<String> = [
        "allow_private_addresses", "backup_path", "object_store_access_key_id", "object_store_bucket",
        "object_store_endpoint", "object_store_path_style", "object_store_prefix", "object_store_region",
        "sign_in_address",
    ]

    static let names: Set<String> = [
        "addresses",
        "allow_private_addresses",
        "audit_retention_days",
        "backup_interval_seconds",
        "backup_path",
        "blob_cleanup_enabled",
        "blob_cleanup_grace_seconds",
        "blob_min_copies",
        "cors_origins",
        "disk_reserve_bytes",
        "enrichment_enabled",
        "enrichment_max_attempts",
        "enrichment_max_blob_bytes",
        "enrichment_max_inflated_bytes",
        "enrichment_max_memory_bytes",
        "enrichment_max_text_chars",
        "enrichment_ocr_enabled",
        "error_reporting_enabled",
        "event_log_retention_days",
        "event_stream_max_viewers",
        "file_fetch_enabled",
        "file_fetch_max_bytes",
        "file_fetch_timeout_seconds",
        "grant_inactivity_days",
        "heartbeat_enabled",
        "heartbeat_url",
        "inbound_backlog_bytes",
        "inbound_backlog_deliveries",
        "inbound_handled_retention_days",
        "inbound_in_flight_bytes",
        "inbound_max_bytes",
        "inbound_pending_retention_days",
        "inbound_retained_bytes",
        "inbound_retained_deliveries",
        "max_bulk_request_bytes",
        "max_request_bytes",
        "name",
        "object_store_access_key_id",
        "object_store_bucket",
        "object_store_endpoint",
        "object_store_path_style",
        "object_store_prefix",
        "object_store_region",
        "object_store_secret_access_key",
        "otel_exporter_otlp_endpoint",
        "otel_exporter_otlp_headers",
        "otel_exporter_otlp_logs_endpoint",
        "otel_exporter_otlp_logs_headers",
        "otel_exporter_otlp_metrics_endpoint",
        "otel_exporter_otlp_metrics_headers",
        "otel_exporter_otlp_traces_endpoint",
        "otel_exporter_otlp_traces_headers",
        "otel_resource_attributes",
        "otel_sample_ratio",
        "otel_service_name",
        "rate_limit_enabled",
        "rate_limit_inbound_requests",
        "rate_limit_keys_requests",
        "rate_limit_requests",
        "rate_limit_window_seconds",
        "revoked_grant_retention_days",
        "row_log_retention_days",
        "sign_in_address",
        "telemetry_enabled",
        "trash_retention_days",
        "unapproved_app_retention_hours",
        "update_check_enabled",
        "version_daily_snapshot_days",
        "version_max_versions",
        "version_recent_days",
        "version_weekly_snapshot_days",
        "webhook_backlog_bytes",
        "webhook_backlog_deliveries",
    ]
}
