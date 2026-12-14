import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Built-in ad / tracker blocker: network rules + cosmetic hiding.
class AdBlock {
  static const domains = [
    'doubleclick.net', 'googlesyndication.com', 'googleadservices.com',
    'google-analytics.com', 'googletagmanager.com', 'googletagservices.com',
    'adservice.google.com', 'pagead2.googlesyndication.com',
    'adnxs.com', 'adsrvr.org', 'advertising.com', 'adform.net',
    'criteo.com', 'criteo.net', 'taboola.com', 'outbrain.com',
    'revcontent.com', 'mgid.com', 'popads.net', 'popcash.net',
    'propellerads.com', 'exoclick.com', 'exosrv.com', 'juicyads.com',
    'trafficjunky.net', 'trafficfactory.biz', 'clickadu.com', 'hilltopads.net',
    'adsterra.com', 'highperformancegate.com', 'profitablegatecpm.com',
    'adcash.com', 'a-ads.com', 'ad-maven.com', 'admaven.com', 'adspyglass.com',
    'onclickads.net', 'onclkds.com', 'syndication.exoclick.com',
    'moatads.com', 'scorecardresearch.com', 'quantserve.com', 'amazon-adsystem.com',
    'rubiconproject.com', 'pubmatic.com', 'openx.net', 'casalemedia.com',
    'smartadserver.com', 'indexww.com', 'bidswitch.net', 'contextweb.com',
    'yieldmo.com', 'sharethrough.com', 'teads.tv', 'lijit.com', 'sovrn.com',
    'media.net', 'zedo.com', 'serving-sys.com', 'adition.com', 'adroll.com',
    'tapad.com', 'bluekai.com', 'krxd.net', 'demdex.net', 'everesttech.net',
    'hotjar.com', 'mouseflow.com', 'facebook.net/en_US/fbevents',
    'ads.twitter.com', 'ads.linkedin.com', 'analytics.tiktok.com',
    'unityads.unity3d.com', 'applovin.com', 'inmobi.com', 'mopub.com',
    'adcolony.com', 'vungle.com', 'chartboost.com', 'ironsrc.com',
    'tsyndicate.com', 'bidvertiser.com', 'richads.com', 'adskeeper.com',
    'ero-advertising.com', 'plugrush.com', 'realsrv.com', 'tubecorporate.com',
    'adtng.com', 'adxxx.com', 'ad.doubleclick.net', 'betteradsystem.com',
    'monetag.com', 'ntvpforever.com', 'yandexadexchange.net',
    'mc.yandex.ru', 'an.yandex.ru', 'adriver.ru',
    // popup / pop-under networks
    'onclicka.com', 'poptm.com', 'popundertotal.com', 'adsco.re', 'adfoc.us',
    'adshort.co', 'clickaine.com', 'yllix.com', 'adzestocp.com', 'hotwords.com',
    'adkernel.com', 'servingcdn.net', 'recreativ.ru', 'gloacm.com',
    'vidoomy.com', 'galaksion.com', 'yesadvertising.com', 'adplugg.com',
  ];

  static const cosmetic = [
    '.adsbygoogle', 'ins.adsbygoogle', '[id^="google_ads"]', '[id^="div-gpt-ad"]',
    '[class*="ad-banner"]', '[class*="advert"]', '[id*="advert"]',
    '[class^="ads-"]', r'[class$="-ads"]', '[id^="ad-"]', r'[id$="-ad"]',
    '.ad-container', '.ad-wrapper', '.ad-slot', '.sponsored', '.sponsor-banner',
    'iframe[src*="doubleclick"]', 'iframe[src*="googlesyndication"]',
    'iframe[src*="ads"]', 'a[href*="doubleclick.net"]', 'a[href*="popads"]',
    '.popup-ad', '.overlay-ad', '#overlay-ad', '.video-ad', '.ytp-ad-module',
  ];

  static List<ContentBlocker> rules() {
    final esc = domains.map((d) => d.replaceAll('.', r'\.')).join('|');
    return [
      ContentBlocker(
        trigger: ContentBlockerTrigger(urlFilter: '.*($esc).*'),
        action: ContentBlockerAction(type: ContentBlockerActionType.BLOCK),
      ),
      ContentBlocker(
        trigger: ContentBlockerTrigger(urlFilter: '.*'),
        action: ContentBlockerAction(
          type: ContentBlockerActionType.CSS_DISPLAY_NONE,
          selector: cosmetic.join(', '),
        ),
      ),
    ];
  }
}
