import 'package:freezed_annotation/freezed_annotation.dart';

part 'device.freezed.dart';
part 'device.g.dart';

/// A paired device; every device has the contributor level
@freezed
abstract class Device with _$Device {
  const factory Device({
    required int id,
    required String name,
    @JsonKey(name: 'last_seen_at') DateTime? lastSeenAt,
    @JsonKey(name: 'created_at') required DateTime createdAt,
    @JsonKey(name: 'updated_at') required DateTime updatedAt,
  }) = _Device;

  factory Device.fromJson(Map<String, dynamic> json) => _$DeviceFromJson(json);
}

/// A one-time code an admin creates to pair a new device
@freezed
abstract class PairingCode with _$PairingCode {
  const factory PairingCode({
    required String code,
    required String name,
    @JsonKey(name: 'expires_in') required int expiresIn,
  }) = _PairingCode;

  factory PairingCode.fromJson(Map<String, dynamic> json) => _$PairingCodeFromJson(json);
}
