# RX Playa · карта исходной реализации

Карта составлена перед переносом по docs/ARCHITECTURE.md и фактическим вызовам кода. В поставленной копии модуль называется sharedUi. Пути ниже даны относительно com/rentalx/playa в app/src/main/java, shared/src и sharedUi/src (включая jvmSharedMain). Это инвентаризация Android. Состояние iOS описано отдельно в README.

## Навигация

| Экран | Код и поведение |
|---|---|
| Оболочка | MainActivity, MainViewModel, FloatingBottomBar, GlassNavBar, MiniPlayer. Пять вкладок, поверх них компактный плеер, стек деталей с возвратом от края. OnboardingScreen запускается при первом входе. |
| Главная | sharedUi/ui/screens/HomeScreen. Профиль, фильтры, RX Wave, быстрые плитки, последние и горизонтальные полки. |
| Избранное | app/ui/screens/FavoritesScreen. Любимые треки, сортировка и пакетная загрузка. |
| Медиатека | sharedUi/LibraryScreen, LibraryGridPage, PlaylistPickerSheet. Закрепление, сетка, плейлисты, источники, локальная музыка. |
| Обзор | sharedUi/ExploreScreen и MoodGenrePlaylistsScreen. Карточки настроений и жанров, подборки. |
| Поиск | sharedUi/SearchScreen, SearchSourceSelector. Площадки, история запросов, подсказки, типы, локальные и текстовые совпадения. |
| Детали | DetailScreen, HistoryScreen, ReplayScreen, DownloadManagerSheet, ListenTogetherScreen. Альбомы, исполнители, плейлисты, история, статистика, загрузки, комнаты. |
| Сейчас играет | sharedUi/ui/player/NowPlayingScreen, PlayerLyrics, SyncedLyricsPanel. Обложка, очередь, текст, скорость, выход, смещение и провайдеры лирики, участники. |
| Настройки | SettingsSheet, SettingsAccountAndAudioSections, SettingsAppearanceAndDownloadsSections, SettingsPerformanceAndSystemSections. Аккаунт, звук, внешний вид, загрузки, производительность, система. Отдельно SourcesScreen, AccountAndScrobblingScreen, EqualizerScreen, DiscordScreen, SpotifyLibraryScreen и формы авторизации. |

Theme.kt задаёт по умолчанию чёрный/белый, поверхности 0D0D0F и 141416, вторичный 8E8E93, акценты D71921, 3D7BFF, 18C07A, FFB020, A066FF и пользовательский RGB. GlassCapabilities и RuntimeGuardController управляют вариантами AUTO/FULL/LITE/OFF. PlaybackService и QueueShuffle разделяют управление аудио и порядок очереди. WaveSession, PersonalWavePlanner, WaveMemory и SourceRadio выбирают семена, исключают повторы и пополняют очередь. LyricsRepository ограничивает параллельность, отменяет устаревшие задачи и держит 120 ответов.

## Сеть по исходникам

Все пути относительно HTTPS, кроме явно указанных WSS. Параметры авторизации и подписанные ссылки сюда не включены.

| Клиент | Маршруты |
|---|---|
| YandexMusicLoginScreen, YandexMusicApi | oauth.yandex.ru/authorize → доверенный OAuth-редирект. api.music.yandex.net GET /account/status, /users/{uid}/playlists/list, /users/{uid}/playlists/{kind}, /playlist/{uuid}, /users/{uid}/likes/tracks?if-modified-since-revision=N, /users/{uid}/likes/artists?with-timestamps=true, /music-history?fullModelsCount=100, /search?type=track, /landing3/chart. POST /tracks формой track-ids по 100, with-positions=true. Порядок лайков по времени от новых, равные стабильно, пустые в конце. |
| YandexMusicSource, SourceRadio | GET /rotor/station/user:onyourwave/tracks?settings2=true&queue=…, /get-file-info для raw Lossless при наличии прав, /tracks/{id}/download-info → URL метаданных XML → CDN. YandexMusicYnison использует wss://ynison.music.yandex.ru/redirector.YnisonRedirectService/GetRedirectToYnison, затем /ynison_state.YnisonStateService/PutYnisonState. docs/YANDEX_MUSIC.md частично устарел относительно реализации стриминга. |
| VkWebAuth, VkIdAuth, VkMusicApi | oauth.vk.com/authorize → oauth.vk.com/blank.html, api.vk.com/method/users.get и /method/audio.search (v=5.199). Отдельно id.vk.ru/authorize и POST /oauth2/auth, /oauth2/user_info, /oauth2/logout. Доступ к audio.* согласуется с VK. MainViewModel также использует сопоставление по метаданным с YouTube. VkPlaylistImporter принимает TXT, CSV, JSON. |
| SoundCloudOAuth, SoundCloudAccountApi | secure.soundcloud.com/authorize PKCE S256 со state → rxmusic://oauth/soundcloud, обмен через backend. api.soundcloud.com GET /me, /me/likes/tracks, /me/playlists, /playlists/{urn}/tracks, /resolve, /tracks/{urn}/streams. POST и DELETE /likes/tracks/{urn}, POST /disconnect. Страницы next_href. |
| SoundCloudApi | api-v2.soundcloud.com GET /resolve?url, /tracks?ids, /search/tracks, /users/{id}/likes, /users/{id}/playlists. media.transcodings и track_authorization возвращают временные CDN-ссылки. |
| Лирика shared/data/lyrics и app/data/lrclib | lrclib.net/api/get и /search, lrc.red/s/, lyrics-api.boidu.dev/getLyrics и /qq/getLyrics, unison.boidu.dev/lyrics, lyrics-api.binimum.org, lyricsplus.prjktla.my.id и зеркала, api-lyrics.simpmusic.org/v1/, apic.musixmatch.com/ws/1.1, lyrics.paxsenix.org, lyrics.kugou.com/search и /download, genius.com/api/search/multi, Megalobiz, YouTube transcript и YTM. Перевод translate.googleapis.com/translate_a/single. |
| Go backend/main.go | GET /, /healthz, /api/time, /api/parties/{code}, /api/parties/{code}/preview, /api/stats/live, /api/stats/live/badge.svg, /invite/{code}, WSS /ws/parties/{code}. POST /api/parties, /api/parties/{code}/join, /api/parties/{code}/leave, /api/presence. GET /api/integrations/soundcloud/config, POST /api/integrations/soundcloud/exchange и /refresh → secure.soundcloud.com/oauth/token. Секрет приложения остаётся у брокера. Это не прокси аудиопотоков. |
| Остальные модули Android | YtMusicRepository, PlayerClient, FlashMusicSource, WebDavClient, SmbClient, AddonClient, Spotify и Discord используют дополнительные API. LocalMediaRepository читает MediaStore и SAF без сетевого маршрута. |

Архитектурная документация описывает также Media3, JNI DSP, USB DAC, Cast, Android Auto, VLESS и Zapret. Они требуют отдельных реализаций или замены на системные возможности iOS.

