$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$projectRoot = Split-Path -Parent $PSScriptRoot
[xml]$manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'AndroidManifest.xml')
$androidNs = 'http://schemas.android.com/apk/res/android'
$versionName = $manifest.DocumentElement.GetAttribute('versionName', $androidNs)
$versionCode = [int]$manifest.DocumentElement.GetAttribute('versionCode', $androidNs)
if ($versionName -notmatch '^\d+\.\d+\.\d+$' -or $versionCode -lt 1) { throw 'Invalid source version.' }
$apkPath = Join-Path $PSScriptRoot 'dist/mosque-display-tv.apk'
$build = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'dist/build-report.json') -Raw | ConvertFrom-Json
$apkHash = (Get-FileHash -LiteralPath $apkPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($apkHash -ne $build.sha256) { throw 'APK differs from the signed build report.' }
$archive = [System.IO.Compression.ZipFile]::OpenRead($apkPath)
try {
  function Read-ApkBytes([string]$name) {
    $entry = $archive.GetEntry($name)
    if (-not $entry) { throw "Missing APK entry: $name" }
    $stream = $entry.Open()
    $memory = [System.IO.MemoryStream]::new()
    try { $stream.CopyTo($memory); return ,$memory.ToArray() } finally { $stream.Dispose(); $memory.Dispose() }
  }
  function Byte-Hash([byte[]]$bytes) {
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-','').ToLowerInvariant() } finally { $hash.Dispose() }
  }
  $names = @($archive.Entries | ForEach-Object { $_.FullName })
  # Verify the complete release inventory, including duplicate names and case changes.
  $expectedEntries = @(
    'AndroidManifest.xml','resources.arsc','classes.dex','res/drawable/mosque_icon.xml','res/drawable/tv_banner.png',
    'META-INF/MANIFEST.MF','META-INF/MOSQUE-D.RSA','META-INF/MOSQUE-D.SF','assets/web/index.html'
  )
  $copiedAssets = @{
    'assets/web/ANDROID_SOURCES_LICENSES.md' = 'android/SOURCES_LICENSES.md'
    'assets/web/DATA_SOURCES.md' = 'DATA_SOURCES.md'
    'assets/update-config.json' = 'android/update-config.json'
    'assets/phone.html' = 'android/phone.html'
    'assets/device-profiles.json' = 'android/device-profiles.json'
  }
  foreach ($file in @('index.html','report-form.js','report-schema.js','report.css')) {
    $copiedAssets["assets/reports/$file"] = "services/reports/public/$file"
  }
  $webFiles = @(
    'assets/announcements/donation-qr.jpg','assets/announcements/etiquette.svg','assets/data/location-catalog.js',
    'assets/fonts/NotoSansArabic-Arabic.woff2','assets/fonts/NotoSansArabic-Latin.woff2','assets/fonts/OFL.txt','assets/fonts/SOURCE.txt',
    'licenses/CleanYourTV-MIT.txt','licenses/CleanYourTV-NOTICE.txt','licenses/Unicode-3.0.txt','licenses/adhan-MIT.txt',
    'licenses/geonames-CC-BY-4.0.txt','licenses/geonames-NOTICE.txt','licenses/hijridate-MIT.txt',
    'licenses/location-display-names-NOTICE.txt','licenses/qrcodegen-MIT.txt'
  )
  foreach ($file in $webFiles) { $copiedAssets["assets/web/$file"] = $file }
  $expectedEntries += $copiedAssets.Keys
  if ($names.Count -ne $expectedEntries.Count -or (Compare-Object -CaseSensitive $expectedEntries $names)) {
    throw 'APK includes missing, duplicate or unexpected entries.'
  }
  foreach ($asset in $copiedAssets.GetEnumerator()) {
    $source = Join-Path $projectRoot $asset.Value
    if ((Byte-Hash (Read-ApkBytes $asset.Key)) -ne (Get-FileHash -Algorithm SHA256 -LiteralPath $source).Hash) {
      throw "Packaged asset differs from source: $($asset.Key)"
    }
  }
  $deviceProfilesBytes = Read-ApkBytes 'assets/device-profiles.json'
  $deviceProfilesHash = Byte-Hash $deviceProfilesBytes
  $deviceProfiles = [System.Text.Encoding]::UTF8.GetString($deviceProfilesBytes) | ConvertFrom-Json
  if ($deviceProfiles.schemaVersion -ne 2 -or $deviceProfiles.profiles.Count -ne 542 -or
      $deviceProfiles.source.commit -ne 'e48b61303a96f5b1af30b9b879355d3d8863c72a' -or
      $deviceProfiles.source.baselineCommit -ne '3cd274f866b71ec15e4f7d8c796514b0baa8033c') { throw 'Pinned community model source mismatch.' }
  $dex = Read-ApkBytes 'classes.dex'
  if ([System.Text.Encoding]::ASCII.GetString($dex,0,4) -ne "dex`n") { throw 'Invalid DEX header.' }
  if (-not [System.Text.Encoding]::ASCII.GetString($dex).Contains('https://mosque-tv-reports-adel2184.netlify.app/api/reports')) { throw 'Report receiver differs from the owner-selected service.' }
  $packedHtml = [System.Text.Encoding]::UTF8.GetString((Read-ApkBytes 'assets/web/index.html'))
  $phonePage = Read-ApkBytes 'assets/phone.html'
  $phonePageHash = Byte-Hash $phonePage
  $phoneHtml = [System.Text.Encoding]::UTF8.GetString($phonePage)
  $dexStrings = [System.Text.Encoding]::ASCII.GetString($dex)
  foreach ($route in @('/api/pairing/state','/api/pairing/apply-settings')) {
    if (-not $phoneHtml.Contains($route) -or -not $dexStrings.Contains($route)) { throw "Missing paired settings route in APK: $route" }
  }
  $policy = [regex]::Match($packedHtml, '<head>\s*<meta http-equiv="Content-Security-Policy" content="([^"]+)">').Groups[1].Value
  $scriptPolicy = [regex]::Match($policy, "(?:^|;\s*)script-src ([^;]+)").Groups[1].Value
  $expectedSources = @("'self'")
  foreach ($id in @('prayer-calculation-library','location-engine-code','profile-store-code','locale-code','setup-provider-code','android-tv-bridge','application-code')) {
    $blocks = [regex]::Matches($packedHtml, ('<script id="' + $id + '">([\s\S]*?)</script>'))
    if ($blocks.Count -ne 1) { throw "Missing or duplicate executable script in APK: $id" }
    $scriptText = $blocks[0].Groups[1].Value -replace "\r\n?", "`n"
    $digest = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [Convert]::ToBase64String($digest.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($scriptText))) } finally { $digest.Dispose() }
    $expectedSources += "'sha256-$hash'"
  }
  if (Compare-Object -CaseSensitive ($scriptPolicy -split '\s+') $expectedSources) { throw 'Script policy does not match trusted scripts in the signed APK.' }
  $sourceHtml = Get-Content -LiteralPath (Join-Path $projectRoot 'index.html') -Raw -Encoding UTF8
  # The packager adds exactly two blocks. Verify all other HTML, data, styles and scripts together.
  $bridge = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'tv-bridge.js') -Raw -Encoding UTF8
  $bridgeBlock = '<script id="android-tv-bridge">' + "`n" + $bridge + "`n</script>`n"
  $expectedPolicy = "script-src " + ($expectedSources -join ' ') + "; worker-src blob:; child-src blob:"
  $policyBlock = "`n" + '<meta http-equiv="Content-Security-Policy" content="' + $expectedPolicy + '">'
  $expectedHtml = $sourceHtml.Insert($sourceHtml.IndexOf('<script id="application-code">',[StringComparison]::Ordinal), $bridgeBlock)
  $expectedHtml = $expectedHtml.Insert($expectedHtml.IndexOf('<head>',[StringComparison]::Ordinal) + 6, $policyBlock)
  if (-not [string]::Equals($packedHtml,$expectedHtml,[StringComparison]::Ordinal)) { throw 'Packaged display differs from the complete reviewed HTML, bridge or script policy.' }
  $jsonCount = 0
  $data = @{}
  foreach ($match in [regex]::Matches($packedHtml,'<script id="([^"]+)" type="application/json">([\s\S]*?)</script>')) {
    $data[$match.Groups[1].Value] = $match.Groups[2].Value | ConvertFrom-Json
    $jsonCount++
  }
  if ($jsonCount -ne 7 -or $data['prayer-data'].records.Count -ne 732) { throw 'Embedded schedule/data coverage missing.' }
  $packagedGuide = $data['display-content-data'].prayerGuide
  $sourceGuide = (Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $projectRoot 'dev/display-content.json') | ConvertFrom-Json).prayerGuide
  if (-not $packagedGuide -or $packagedGuide.postPrayer.Count -lt 1 -or
      ($packagedGuide | ConvertTo-Json -Depth 8 -Compress) -cne ($sourceGuide | ConvertTo-Json -Depth 8 -Compress)) {
    throw 'Offline prayer guide in APK differs from the verified source.'
  }
  if ($data['config-data'].silentPhoneReminder -ne $true -or $data['config-data'].postPrayerMinutes -ne 5) {
    throw 'Unexpected prayer reminder defaults in APK.'
  }
  $friday = $data['config-data'].fridayProgram
  if ($packagedGuide.fridayAdhkar.Count -ne 9 -or $packagedGuide.khutbah -cne 'الرجاء إغلاق الجوال والإنصات للخطبة' -or
      $friday.enabled -ne $true -or $null -ne $friday.startTime -or $friday.noticeTime -ne '11:00' -or $friday.cardSeconds -ne 30) {
    throw 'Friday display content or sunrise-to-11-AM defaults are missing from APK.'
  }
  $setupCalendar = $data['setup-calendar-data']
  if ($setupCalendar.rangeStart -ne '1924-08-01' -or $setupCalendar.rangeEnd -ne '2077-11-16' -or $setupCalendar.months.Count -ne 1897) { throw 'Complete local setup calendar missing.' }
  $catalogHash = Byte-Hash (Read-ApkBytes 'assets/web/assets/data/location-catalog.js')
  $enabled = @($data['slides-data'] | Where-Object { $_.visible -ne $false -and $_.type -eq 'text' })
  if ($enabled.Count -ne 18) { throw 'Requested adhkar are missing.' }
  $qrHash = Byte-Hash (Read-ApkBytes 'assets/web/assets/announcements/donation-qr.jpg')
  if ($build.badging -notmatch "package: name='sa.mosque.display'" -or $build.badging -notmatch 'leanback-launchable-activity:') { throw 'TV launcher or package missing.' }
  if (-not $build.badging.Contains("versionCode='$versionCode'") -or -not $build.badging.Contains("versionName='$versionName'") -or $build.manifestTree -notmatch 'android.intent.category.HOME' -or $build.manifestTree -notmatch 'android.intent.category.DEFAULT') { throw 'Updated HOME candidate filter/version missing.' }
  $permissions = @([regex]::Matches($build.badging,"uses-permission: name='([^']+)'") | ForEach-Object {$_.Groups[1].Value})
  $expectedPermissions = @('android.permission.INTERNET','android.permission.ACCESS_NETWORK_STATE','android.permission.REQUEST_INSTALL_PACKAGES')
  if (@(Compare-Object $expectedPermissions $permissions).Count -ne 0) { throw 'Unexpected app permission set.' }
  $updateConfig = [System.Text.Encoding]::UTF8.GetString((Read-ApkBytes 'assets/update-config.json')) | ConvertFrom-Json
  if ($updateConfig.owner -ne 'adel2184' -or $updateConfig.repository -ne 'mosque-tv' -or $updateConfig.metadataAsset -ne 'update.json') { throw 'Wrong update repository.' }
  $signatureLines = $build.signatureVerification -split '\r?\n'
  foreach ($scheme in @(2,3)) {
    if ($signatureLines -cnotcontains "Verified using v$scheme scheme (APK Signature Scheme v${scheme}): true") { throw 'Signature verification did not pass.' }
  }
  $certDigest = 'certificate SHA-256 digest: 4cb9564d63fd3f037d12e2ed98af1bf7255a7fb7ef53d6a57aba020b5e9b061e'
  if ($signatureLines -cnotcontains 'Number of signers: 1' -or ($signatureLines -cnotcontains "Signer #1 $certDigest" -and $signatureLines -cnotcontains "V3.0 Signer: $certDigest")) { throw 'Signing identity changed; upgrade would not preserve installed app.' }
  $result = [ordered]@{
    verifiedAt = [DateTime]::UtcNow.ToString('o'); apkSHA256 = $apkHash; apkBytes = (Get-Item -LiteralPath $apkPath).Length
    entryCount = $names.Count; minSdk = $build.minSdk; targetSdk = $build.targetSdk; versionName = $versionName; versionCode = $versionCode; tvLauncher = $true; homeCandidate = $true
    requestedPermissions = $permissions; updateRepository = 'adel2184/mosque-tv'; signatureV2 = $true; signatureV3 = $true; originalSigningIdentity = $true; coreScriptUnchanged = $true; tvBridgeMatchesSource = $true
    packagedScriptHashes = $expectedSources.Count - 1; phonePageMatchesSource = $true; phonePageSHA256 = $phonePageHash; phonePageBytes = $phonePage.Length; pairedSettingsRoutes = 2; postPrayerCards = $packagedGuide.postPrayer.Count
    fridayCards = $packagedGuide.fridayAdhkar.Count; fridayNoticeTime = $friday.noticeTime
    embeddedJsonBlocks = $jsonCount; prayerRecords = 732; adhkar = $enabled.Count; originalQrSHA256 = $qrHash
    locationCatalogSHA256 = $catalogHash; setupCalendarStart = $setupCalendar.rangeStart; setupCalendarEnd = $setupCalendar.rangeEnd; setupCalendarMonthStarts = $setupCalendar.months.Count
    communityProfiles = $deviceProfiles.profiles.Count; communityProfilesSHA256 = $deviceProfilesHash; localReportAssetsMatch = $true; reportReceiver = 'https://mosque-tv-reports-adel2184.netlify.app/api/reports'
    licensesIncluded = $true; privateSigningFilesIncluded = $false
    deviceTests = 'NOT PERFORMED BY THIS SCRIPT: this audit checks package contents and build verification only. See TEST_REPORT_TV.md for version-specific physical-device results.'
  }
  $result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'dist/package-audit.json') -Encoding utf8
  $result | ConvertTo-Json -Depth 6
} finally { $archive.Dispose() }
