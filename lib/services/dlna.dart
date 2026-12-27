import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Experimental DLNA/UPnP casting: SSDP discovery of MediaRenderers plus
/// basic AVTransport SetAVTransportURI + Play. Not all TVs accept every
/// stream format; failures surface as errors in the UI.
class DlnaDevice {
  const DlnaDevice({
    required this.name,
    required this.location,
    this.avTransportControlUrl,
  });

  final String name;

  /// Device description XML URL.
  final String location;

  /// Resolved AVTransport control endpoint, if found.
  final String? avTransportControlUrl;
}

class DlnaService {
  static Future<List<DlnaDevice>> discover({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final locations = <String>{};
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      const search =
          'M-SEARCH * HTTP/1.1\r\n'
          'HOST: 239.255.255.250:1900\r\n'
          'MAN: "ssdp:discover"\r\n'
          'MX: 3\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          '\r\n';
      socket.send(
        utf8.encode(search),
        InternetAddress('239.255.255.250'),
        1900,
      );
      final done = Completer<void>();
      Timer(timeout, () {
        if (!done.isCompleted) done.complete();
      });
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket!.receive();
        if (datagram == null) return;
        final text = utf8.decode(datagram.data, allowMalformed: true);
        final m = RegExp(
          r'LOCATION:\s*(\S+)',
          caseSensitive: false,
        ).firstMatch(text);
        if (m != null) locations.add(m.group(1)!.trim());
      });
      await done.future;
    } finally {
      socket?.close();
    }

    final devices = <DlnaDevice>[];
    for (final location in locations) {
      try {
        final resp = await http
            .get(Uri.parse(location))
            .timeout(const Duration(seconds: 5));
        if (resp.statusCode != 200) continue;
        final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
        final name =
            RegExp(r'<friendlyName>([^<]+)</friendlyName>')
                .firstMatch(body)
                ?.group(1)
                ?.trim() ??
            Uri.parse(location).host;
        String? controlUrl;
        final serviceBlocks = RegExp(r'<service>([\s\S]*?)</service>')
            .allMatches(body);
        for (final block in serviceBlocks) {
          final text = block.group(1)!;
          if (text.contains('AVTransport')) {
            final control = RegExp(r'<controlURL>([^<]+)</controlURL>')
                .firstMatch(text)
                ?.group(1)
                ?.trim();
            if (control != null) {
              controlUrl = Uri.parse(location).resolve(control).toString();
            }
          }
        }
        devices.add(
          DlnaDevice(
            name: name,
            location: location,
            avTransportControlUrl: controlUrl,
          ),
        );
      } catch (_) {
        // Ignore devices whose description cannot be fetched.
      }
    }
    return devices;
  }

  /// Ask the renderer to play [mediaUrl]. Throws on SOAP errors.
  static Future<void> cast(
    DlnaDevice device,
    String mediaUrl, {
    String title = '',
  }) async {
    final control = device.avTransportControlUrl;
    if (control == null) {
      throw Exception('该设备未提供 AVTransport 控制接口');
    }
    final metadata = _didl(title.isEmpty ? mediaUrl : title, mediaUrl);
    await _soap(
      control,
      'SetAVTransportURI',
      '<InstanceID>0</InstanceID>'
          '<CurrentURI>${_xmlEscape(mediaUrl)}</CurrentURI>'
          '<CurrentURIMetaData>${_xmlEscape(metadata)}</CurrentURIMetaData>',
    );
    await _soap(control, 'Play', '<InstanceID>0</InstanceID><Speed>1</Speed>');
  }

  static Future<void> _soap(
    String controlUrl,
    String action,
    String args,
  ) async {
    final body =
        '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$action xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">'
        '$args</u:$action></s:Body></s:Envelope>';
    final resp = await http
        .post(
          Uri.parse(controlUrl),
          headers: {
            'Content-Type': 'text/xml; charset="utf-8"',
            'SOAPAction':
                '"urn:schemas-upnp-org:service:AVTransport:1#$action"',
          },
          body: body,
        )
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('投屏失败：设备返回 HTTP ${resp.statusCode}');
    }
  }

  static String _didl(String title, String url) =>
      '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${_xmlEscape(title)}</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '<res protocolInfo="http-get:*:video/*:*">${_xmlEscape(url)}</res>'
      '</item></DIDL-Lite>';

  static String _xmlEscape(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}
