// SPDX-License-Identifier: AGPL-3.0-or-later
// Port of xmly/rewards.py. No advertisement completion fields are fabricated.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

import '../models/xmly_models.dart';
import 'xmly_client.dart';
import 'xmly_crypto.dart';
import "../services/app_log.dart";

/// Manual listening-time claim. Every failure is local-only and returns null.
class XmlyRewards {
  XmlyRewards(this.client, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now {
    AppLog.instance.trace("lib/api/xmly_rewards.dart::XmlyRewards.new");
  }
  final XmlyClient client;
  final DateTime Function() _clock;
  final _lock = Lock();
  static const _salt = '0ab3443b71834b33be675af744d76ef0aaa74cd2b60c4b67';
  static const _path = '/lite-earn/ting/welfare/';

  String _uid() {
    AppLog.instance.trace("lib/api/xmly_rewards.dart::XmlyRewards._uid");

    final credentials = client.credentials;
    if (!client.accountAvailable || credentials == null) {
      throw XmlyException('login_expired', '领取或查询听时需要有效的登录态');
    }
    if (!RegExp(r'^[1-9][0-9]*$').hasMatch(credentials.uid)) {
      throw XmlyException('auth_required', '登录态缺少有效账号标识');
    }
    return credentials.uid;
  }

  static Map<String, dynamic> _result(Map<String, dynamic> response) {
    AppLog.instance.trace("lib/api/xmly_rewards.dart::XmlyRewards._result");

    final data = response['data'];
    if (data is! Map<String, dynamic> || data['success'] is! bool) {
      throw XmlyException('invalid_response', '福利响应缺少明确结果');
    }
    if (data['success'] != true) {
      throw XmlyException(
        'reward_rejected',
        '福利请求未成功，请在官方 App 检查',
        definitive: true,
      );
    }
    return data;
  }

  Map<String, dynamic> _payload() {
    AppLog.instance.trace("lib/api/xmly_rewards.dart::XmlyRewards._payload");

    final uid = _uid();
    final request = const Uuid().v4();
    final timestamp = _clock().millisecondsSinceEpoch;
    final signature = md5
        .convert(
          utf8.encode('${[request, uid, '$timestamp'].join('&')}&$_salt'),
        )
        .toString();
    return {
      'requestId': request,
      'uid': int.parse(uid),
      'ts': timestamp,
      'signature': signature,
      'ticket': XmlyCrypto.freshTicket(
        client.credentials!,
        attributes: 'b=lite&s=lite_time_reward&u=$uid',
      ),
    };
  }

  /// Returns the refreshed balance, or null when the claim failed silently.
  Future<Quota?> claim() {
    AppLog.instance.trace("lib/api/xmly_rewards.dart::XmlyRewards.claim");
    return AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/api/xmly_rewards.dart::XmlyRewards.claim.closure#1",
      );

      try {
        return await _lock.synchronized(() async {
          AppLog.instance.trace(
            "lib/api/xmly_rewards.dart::XmlyRewards.claim.closure#1.closure#1",
          );

          await client.withBalanceChange(() async {
            AppLog.instance.trace(
              "lib/api/xmly_rewards.dart::XmlyRewards.claim.closure#1.closure#1.closure#1",
            );
            await _claim();
          });
          return await client.queryQuota();
        });
      } catch (_) {
        return null;
      }
    }, localOnly: true);
  }

  Future<void> _claim() async {
    AppLog.instance.trace("lib/api/xmly_rewards.dart::XmlyRewards._claim");

    final payload = _payload();
    client.invalidateQuota();
    // Empty business fields are accepted by the original official protocol;
    // generated identity/signature/ticket are still mandatory. Never replay POST.
    final response = await client.request(
      'POST',
      XmlyClient.welfare,
      '${_path}rewardDuration/ts-${payload['ts']}',
      data: payload,
    );
    _result(response);
  }
}
