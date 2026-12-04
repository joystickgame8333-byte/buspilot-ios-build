# BusPilot 0.6

مشروع بناء BusPilot لنظام iOS. تجمع التجربة بين عارض خرائط محلي ومختبر ملاحة على مسار ثابت. وضع القيادة الحية محجوب.

يبني GitHub Actions التطبيق باستخدام مدخلات خرائط مولّدة لاختبارات المحاكي. يتضمن الكود بيانات خط 381 المستندة إلى نشرات GTFS الرسمية. يتطلب بناء الواجهة محليًا Xcode وXcodeGen. [المصدر الرسمي لبيانات GTFS](https://www.gov.il/he/pages/gtfs_general_transit_feed_specifications)

```sh
xcodegen generate
xcodebuild -project BusPilot.xcodeproj -scheme BusPilot -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

حزمة الاختبار الشخصية تُجهّز على الكمبيوتر المحلي باستخدام النسخة غير الموقّعة ومصادر الخرائط المحلية المصرّح باستخدامها.

```sh
python Scripts/package_private_wzdf.py BusPilot-iPhone-unsigned.ipa tiles_nt.db BusPilot-0.6-Local.ipa --waze-ipa "Waze.ipa"
```
