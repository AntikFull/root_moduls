Пресеты стратегий nfqws2-android (zapret2 / nfqws2 bf03efeff)

Каждый файл strategy_N содержит заголовки метаданных и один или несколько
профилей nfqws2, разделенных строкой --new:
  # NAME=<короткое имя>
  # DESC=<описание>
  # MODE=DIRECT   (опционально, для strategy_1 — запуск без обхода)

Поддерживаемые подстановки при сборке аргументов в service.sh:
  {TCP_PORTS} — значение TCP_PORTS из nfqws2.conf
  {UDP_PORTS} — значение UDP_PORTS из nfqws2.conf
  @blobs/file — полный путь @$MODDIR/blobs/file

Глобально объявленные блобы (доступны в стратегиях и CUSTOM):
  tls_google, tls_vk, tls_sber, tls_iana,
  quic_google, quic_vk, discord_ip_discovery, stun_fake, zero_256

Исключения exclude.list и ipset_exclude.list автоматически подключаются
в КАЖДЫЙ профиль через --template=excl / --template=hosts и --import=...

Список пресетов:
  strategy_1  — DIRECT (без обхода DPI)
  strategy_2  — COMPAT_FAKE (универсальная: TLS fake + multidisorder + QUIC)
  strategy_3  — SIMPLE_ALT4 (tcp_seq=-10000/tcp_ack=-66000 + multisplit + QUIC)
  strategy_4  — SPLIT_SAFE (без фейков: чистый multidisorder + udplen)
  strategy_5  — FAKE_TLS_GOOGLE (фейк google.com + multisplit + QUIC google)
  strategy_6  — FAKE_TLS_RU_BADSEQ (фейк sberbank.ru + badseq + seqovl + QUIC)
  strategy_7  — FAKE_TLS_VK_MIDSLD (фейк vk.com + tcp_ack=-66000 + QUIC vk)
  strategy_8  — YOUTUBE_DISORDER_COMBO (рекомендуемый YouTube/TLS + QUIC google)
  strategy_9  — DISCORD_VOICE_WEBRTC (TCP + QUIC + Discord Voice/STUN UDP)
  strategy_10 — CLOUDFLARE_EXTSPLIT (tls_ext_split с sniext+midsld + fake + QUIC)
  strategy_11 — ALT14_MULTI_ALL (современный универсал: TLS + HTTP + QUIC + UDP)
