//// Written by `test/fixtures.mjs`; do not edit. Only the tests use it.

use xfn/bridge/protocol.{Certificate, Receipt, Transfer}

pub const bridge_party =
  #"4aef87004342594c30a2a2fad8792870a268c1b4443385fb19ec23865c9237af"

pub const xfn_party =
  #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164"

pub const outgoing =
  Transfer {
    source_chain_id: 4294969111,
    source_bridge: #"4aef87004342594c30a2a2fad8792870a268c1b4443385fb19ec23865c9237af",
    source_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
    destination_chain_id: 1,
    destination_bridge: #"0000000000000000000000001b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b",
    destination_token: #"0000000000000000000000007070707070707070707070707070707070707070",
    nonce: 76280233071162803739787993431531803987840896104569635861484429804406541413945,
    depositor: #"306be80e3a259b30ffaae2e6198b3956fd23de8a04a2c9fcb2065b43a8efcc8b",
    recipient: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    amount: 5000000,
    minimum_recipient_amount: 4900000,
    hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
    refund_after: 2000,
    burn_before: 3000,
  }

pub const outgoing_id =
  #"e3201b98dbc438fa021d2a2fdf069002bbb4ca7ad6418e8ef4034ff90e7013f3"

pub const incoming =
  Transfer {
    source_chain_id: 1,
    source_bridge: #"0000000000000000000000001b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b",
    source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
    destination_chain_id: 4294969111,
    destination_bridge: #"4aef87004342594c30a2a2fad8792870a268c1b4443385fb19ec23865c9237af",
    destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
    nonce: 7,
    depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
    amount: 5000000,
    minimum_recipient_amount: 4900000,
    hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
    refund_after: 2000,
    burn_before: 3000,
  }

pub const incoming_id =
  #"1e714a82631a78eba9d2e1d4880cca0cd517866a1bde24e1cdc15c9dfd7e20f0"

pub const receipt =
  Receipt {
    transaction_reference: #"d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1",
    index: 4,
    block_number: 99,
    block_hash: #"d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2",
  }

pub const receipt_hash =
  #"fbf8ca117b52397d857e8350270f0dcb64ec5b86c772f0cf69fd9116f333c8ce"

pub const preimage =
  #"5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e"

pub const group_a =
  [
    #"0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
    #"02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5",
    #"02f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9",
  ]

pub const group_b =
  [
    #"02e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13",
    #"022f8bde4d1a07209355b4a7250a5c5128e88b84bddc619ab7cba8d569b240efe4",
    #"03fff97bd5755eeea420453a14355235d382f6472f8568a18b2f057a1460297556",
  ]

pub const lock_finalized =
  Certificate {
    epoch: 1,
    valid_until: 5000,
    signatures_a: [
      #"bb06a5ca210281f28ca0fab444436080fdfeaffbaacf04c50609e7fd64626b4f6245cf4a4cfe114f9919f64676c4a8536d5752c969fd01ceca5ade98245254b6",
      "",
      #"9201464a36223bd5399059711f65fbc3b3ec7ca72fadc714c20c9e25563bdfd14fd08b530fed992fa3362ef142ccbe8db8c5bbd44b61ea241bce621381701332",
    ],
    signatures_b: [],
  }

pub const registry_finalized =
  Certificate {
    epoch: 1,
    valid_until: 5000,
    signatures_a: [
      #"5e3cdc5ab800bf4e441e8c13308092cad4b95bf5c8a8ebe3d0c065edbdad38477c042e0dc7a10211753e4bdab61c74281a0450f2dfe0867186be27a92986e7bf",
      "",
      #"ac72a7e986a573dab15034b2c5dbc08fd3b3b74a6500ced986673d4d2c2c0f93123d7f5dcbab513579f3f7b1457664161e3368ca276fa3b8c0958b80672c508c",
    ],
    signatures_b: [],
  }

pub const authorize_burn =
  Certificate {
    epoch: 1,
    valid_until: 5000,
    signatures_a: [],
    signatures_b: [
      #"5b2f7876948c94672ca470c3b45af5e1c0ca41e673bbf7634dbd7375d611a6fb1e5b318c8f857903ee126aef6c0119c142f4139facc78e722755a14e02a9a6c9",
      "",
      #"80badda7f7df8b51f5bbf4f95ba0d543274c729644e579f3f7fa2febbd5d1ed66ce81946ff1648da5dcf315e91b55fd18ea0ad1a1b1575837b0661d31708ded9",
    ],
  }

pub const burn_finalized =
  Certificate {
    epoch: 1,
    valid_until: 5000,
    signatures_a: [
      #"3ddcb8d4966064a9e4229ef13e0eefec4a2909b332039a29323b9aafcd6c709644e1c06e46f91018d502b76371ddaf4e59a903062da4d9b621d53611561061eb",
      "",
      #"f756ca735992df89f78faa27d4a573c7d174610550e6f154928c29fd7fdb1b282a2b2c87ec880d6332c985f4ac67fae77e6a97a89ccab8fbeee3ccf07698120b",
    ],
    signatures_b: [
      #"68bd28fe97dda01969bd0b25300c80d8ae58db5e432a96fc734ec523645f31891ab502d753e25343cb7b70da064515899f930edd11c8d82aeb494686c7d39ec9",
      "",
      #"51db310f97135d9cb83c2846749d805fa6b70bdc7ca98a5b4f6718441d33f7f218d3f10d5e69f94c3e0ed81678db2f32fd6e9e3076f9f382b849a4e5b6dd3456",
    ],
  }

pub const predecessor_party =
  #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608"

pub const predecessor_counterpart =
  #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"

pub const inherited =
  Transfer {
    source_chain_id: 1,
    source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
    source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
    destination_chain_id: 4294969111,
    destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
    destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
    nonce: 9,
    depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
    amount: 5000000,
    minimum_recipient_amount: 4900000,
    hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
    refund_after: 2000,
    burn_before: 3000,
  }

pub const inherited_id =
  #"a41cf5cb4ebe1e110e15edd7b39e80bff69139241b99ddf4b46c681428495128"

pub const inherited_burn_finalized =
  Certificate {
    epoch: 1,
    valid_until: 5000,
    signatures_a: [
      #"616470c43bf81f6f0bb9680573efa1db1edd096466bfa4f3ff82c1e4883dad904ac4f194d201eef84d32aeccb783bc72770421ff6f88d04203cd48f57b48efa9",
      "",
      #"4f50ae74a39fea3a2074eb6d9bc0331ee003943e9efea5d39692b90cfa044c341882891bb1f04600d212df302a2dbe95990c0a5c8fb92eecfb04ffa60ac42067",
    ],
    signatures_b: [
      #"e04409f3c80f6b799c7c546b5e93710dab3aee8090d97558f70cd1596e4a38dd7ec0e8bf1f1e710ec69d4902ee09d466c83137e89821c191c63047c217e49cac",
      "",
      #"7b5c9bcf9257e89fd295d4a51b4e191219a2b416c9ff4df7cb097ea5559e4c9d702f28ac07fffa5909aa13abd5e25b8be1c667c6f5b85f643c8c67859cf7609e",
    ],
  }

pub const strays =
  [
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
        source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
        destination_chain_id: 4294969111,
        destination_bridge: #"e14f35ac61ad4c9305ae57c3f57cd2065e668700229b2ca0483c4994c29ad6fc",
        destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
        amount: 5000000,
        minimum_recipient_amount: 4900000,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"ac9af35f01e529decda3dced03d6786652f4729615c4c177394a6c8eb47e4ea8",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"d99a35677ca7e67b394ee0fe06af34d222cb1de9313d7555c70d8080c882e5787c72f63fd880b9c7ac196205ce5dbb0d902fbb4ab26d2a9ac197005fe284cab9",
          "",
          #"06ee447de9b47452133833818fdd15e6311685861a831a318c59c964482610d27562acbfda866e936b06bd6a4a59a31bb87dc4a0b3696bde04b4d0e7d5e2be8d",
        ],
        signatures_b: [
          #"a72e74ece859722a0927da1d3484bd5a84a79eee46b3a8bf4489ef29027580ac419744dd3151c0aa1ba88c1c16b6ae2fa93927ae8bfd0c8a92bf86a3e45ef1bb",
          "",
          #"feb9189dc5eead89e23931691eeaef91ce64dc84f9a52fd1c46bb9e1823ce05444bd9a5dff37736f58ad6613275cd6c08b3c37c2175a1435e10b3bef82dfa1b0",
        ],
      },
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"0000000000000000000000001b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b",
        source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
        destination_chain_id: 4294969111,
        destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
        destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
        amount: 5000000,
        minimum_recipient_amount: 4900000,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"7bd6025daab4fe061d7c097646b415925234ef54cf320a18fe9399dfde2f2f49",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"484607c5def41db5989d8e4de2f763a3d3e22c7a8b0db4ea3f781fd2c7c7bdcc07e6252c0e3a5c6edf1b06c7891586a80e51d3517f7d5fdd09ec968f4af663b5",
          "",
          #"abd540c10d9b10fff33d5caf79c56ab4b143040ee1f3e8125f56b8cb1c4622b342d04b5bca7a257cd21833840050128765b83f5e8009aa4259c0ccf4c0c71478",
        ],
        signatures_b: [
          #"62c689a83de3f40fb9984c6afbc7e96d54dfbcf71f91789f21dac835c10148c377ae652f43c72be2c83408d8e146c465bf7d96b11a37183a1c880a58e5329dc0",
          "",
          #"4b96a8140d478cbc0bd48e7d9ada57ef2924d8b105783bbb7960eea5d9e86c9351814a7eb2842766088a14b28e11d16e670b12bd3d5255bac723f6377c91e8e8",
        ],
      },
    ),
    (
      Transfer {
        source_chain_id: 2,
        source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
        source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
        destination_chain_id: 4294969111,
        destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
        destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
        amount: 5000000,
        minimum_recipient_amount: 4900000,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"62d9cc83f8d6de899f346e07bc6c967e54cdec2ed68eb60089190a112b832a1a",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"5a88cc7802fe63d44615c2574b7490b89d041f3249a0bcbaa20435af80656aed5df723f60ba979a823e71defd0cec1a30bf417ada49b85b34028a78913d8b10a",
          "",
          #"6fd571f78927b6ec80d0376798825d9f6e0f74fe627be38fb530a3b300e303dc0ba9c6e0d3c841ecaebda76a45404cee48f1c01e476120bb52203f9f30600229",
        ],
        signatures_b: [
          #"24308101eb53b795863561e1dd882be732516595d1d5f2b2e3e48c226e57d9b927ea8ac50d0c2a55b8bb8df9316b34d405fc7191ee4158046d7735cef87e3eaa",
          "",
          #"aadd69fe847ba2e59a5a8c4a7d00c7136b13cf6f5eb135582a2377d5ac34f39026ba888a6f6fe4749813cbc395219c00c7c5b436c3c6347db7b009f72f1d8793",
        ],
      },
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
        source_token: #"0000000000000000000000007171717171717171717171717171717171717171",
        destination_chain_id: 4294969111,
        destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
        destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
        amount: 5000000,
        minimum_recipient_amount: 4900000,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"0d71900cbfa6095ac7e06b6ef05c60c0cb3fe259575b4d4a18182ab5aebc2953",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"ac2144cb96e06bcc1a475571e8ced35db926b503dde9193e954c8e6efbbe34327bfa9845ce99d37419ab10f2e8416139b76455c088e39375ffb672434318c19f",
          "",
          #"9dd3fd5dc8045d13c96e8f08e98f7bc58a9e6394e5cf1ccb8d357d3782db4aa440b463f3401ea022a3c0b0fee0301c1194d222ac888c405f9c3bc86643c04dd6",
        ],
        signatures_b: [
          #"fb1fd1d9a3dc3307ef74823a287b8ae4ea83a49f590282860511b81a80b1db7a5e142bd41dcff93ed6f5f9d4d7ef09da873e21d92365eab3701e7b088c0034a5",
          "",
          #"43c617a8d64c94860310bfedbe377b7024e02e01ab1e040306bf908d16f5f46766c73e39f315360db69d5fe345dbb370177a256f5487d7e1dac64b41c8a83dd2",
        ],
      },
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
        source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
        destination_chain_id: 1103806596887,
        destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
        destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
        amount: 5000000,
        minimum_recipient_amount: 4900000,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"84c63c35889fe7ccacc7786efee3cb4b9ed653f1690622bee29f35fa7fd7647b",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"25ca66dd660ede1501bf2855945ebd92d01f06bdbb635a26de37640b4e24e39231b826cfe949292bba7fc6b17ab6728b7f5ae88d31e12a1ebb0a70f04d2be78c",
          "",
          #"ba3118c336072136437e40ec014f4ef4d9925a20a729d696b993bd22d0a915416d8bd09a6d8370e622c0b2e32becb2c1b61982af77c7849c2d0b3e5e0f69a5f5",
        ],
        signatures_b: [
          #"1deb5cf53d04c4d0daa5ae7c813c2e67533a34b9fccb067aa5818a24a639ec3c6a32d5bc55937c05d2835abc1a9956eb91159374b536187e5414f481c68d78ce",
          "",
          #"405453ebd57709768a164957019c96c05f8e3403b1c57f527294c51f3c36707e6e94e97d2c77a1881958ec912c46a76676f03e24a8bead82f6ece4f425631ae5",
        ],
      },
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
        source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
        destination_chain_id: 4294969111,
        destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
        destination_token: #"e14f35ac61ad4c9305ae57c3f57cd2065e668700229b2ca0483c4994c29ad6fc",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
        amount: 5000000,
        minimum_recipient_amount: 4900000,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"7e9c1b37d96bc4f973e3ce74ff2a6a5b9870c25d35b76f34c4a2f520a70c6294",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"22106e6d431f0387f01dd7591b285cbb46df47b0430532479cab0ebfd3d0d851261f7a1f6aac294b59c445fbc64d4721dba2f0b1b0cd51135b1945cfacc0311b",
          "",
          #"be91579238ad588bb6592c4b605a76b97b293a93ff68def0963d4ddf009f485a4b72f8ed5ced5fedfd45eef76cfb5323a6154340a2cd7db1f82790cfa1aaab81",
        ],
        signatures_b: [
          #"b6369615db8571c338ab16947f8418977fd4fc458639dce59ead9deea718686d71eb8ddb3651f4b572e8a394ef3e48dddb4f0fdced8b05c79eeafe7702740f76",
          "",
          #"2edf428dc7a7b96a20a5a2a9633341fd12d4b72338223857c470477f572c97ea21411b5364a20bd6467317af89e10a4c947226e7d60433e7f4ac0198e6b36198",
        ],
      },
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
        source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
        destination_chain_id: 4294969111,
        destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
        destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"306be80e3a259b30ffaae2e6198b3956fd23de8a04a2c9fcb2065b43a8efcc8b",
        amount: 5000000,
        minimum_recipient_amount: 4900000,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"fc856ba6d3ccf088979e338c63b1a29be42ad86556229f1c29f30401b7380a0e",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"290a6bb54f58f59bdb946eab6772ae8ee1f519217f6fd9fd9f893715862129de382fbb1f91cda69adf849de1982d95e1c5fab422b17dfe9b2f73d17c9f7d5a1d",
          "",
          #"824b69339f5aed8ffb865a6dee52df57f5dcbe9a058094e72c054fe296009f9a320832551b068313103c947f3534e9a1576ce717630e1b9124063f4134cc6c5a",
        ],
        signatures_b: [
          #"ca77971ef4228d9a63b2903414181e8a07809d2e80f6c4162d7838396d0a17065e16c12f27ef04b17099938e97431d225257ea83dbe2503fe37dfbb77b44c824",
          "",
          #"82a3a0b505e4dc88730315a5a53c71e371c8cfca05d0cb8dcfac5d3169efe5771b9547ee3ef5ed8a19ba39e02336a4166347b9853ec5044d269bac3926e36682",
        ],
      },
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
        source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
        destination_chain_id: 4294969111,
        destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
        destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
        nonce: 9,
        depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        recipient: #"cdff8bf0920637ea5c6426ffedd730a72556871033595bf7bb98ec77b1789891",
        amount: 5000000,
        minimum_recipient_amount: 5000001,
        hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
        refund_after: 2000,
        burn_before: 3000,
      },
      #"aba44a2a11f0576b79bc16eef43d32af2c79a7775a5f3f0470bb1d7e3c031e81",
      Certificate {
        epoch: 1,
        valid_until: 5000,
        signatures_a: [
          #"a9ff80a635c6214921a19214f3de3f675fdb4c3f5133b2e47bd4b592ec5c26876df8c9e657f34a4b2b1126999eb54d34b7c4002fe907ed7ea3fbf507e52ec4ca",
          "",
          #"1036870afabe9d224c6d43efd2bb10440488ee77c1365797a082d131fe564ff80d4954df65566316d1a1558f7addcc97e72259a029b2da11f906f218d92fc247",
        ],
        signatures_b: [
          #"bced46f9e3241d0c57c15b57703a98ee1b93f448c39f4b90f403113adaaf86af0ceeafaa4265bfba04670101ccf5ebd427ddb83554a22230538671ec97a86cce",
          "",
          #"49fdcf310f0c3518ec28cce4c836d711dbb5b0eb535d4e6edd3eb6dc2e6707766a78f62f2c678cb12248b5014095db396c73d7e7a7a46aa1985894650485c944",
        ],
      },
    ),
  ]

pub const stray_to_the_bridge =
  (
    Transfer {
      source_chain_id: 1,
      source_bridge: #"0000000000000000000000000b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b",
      source_token: #"0000000000000000000000007070707070707070707070707070707070707070",
      destination_chain_id: 4294969111,
      destination_bridge: #"8a2dec7380b06b50dd8b96e55a71e59b2e4094c292ba188861a4d33effda4608",
      destination_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
      nonce: 9,
      depositor: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      recipient: #"4aef87004342594c30a2a2fad8792870a268c1b4443385fb19ec23865c9237af",
      amount: 5000000,
      minimum_recipient_amount: 4900000,
      hashlock: #"9985b2e4b9b71b28ce59ea5ce77f0b110637b625c6d7f41e982c9510940a2056",
      refund_after: 2000,
      burn_before: 3000,
    },
    #"c39d0586c93d176f365657fcaf4daefd8c7e96849be57be3e5f918154d64e78f",
    Certificate {
      epoch: 1,
      valid_until: 5000,
      signatures_a: [
        #"ad5fce7a94dd1afad15f91b9a8ed2cf67df317dd815c231bf22bde4af319288d595c2587aa7a0e605e0662c7ddb92325f077b16e6de703c177e26aa36fd55002",
        "",
        #"647abff93a8d623167b9a4c1f1dc33c8ea29a448df9146000f36249f84ffab60612f2703f226ee4a6e205b585db192896c78804db5c16835b62340e18f276391",
      ],
      signatures_b: [
        #"890fae0f53c9d86b04d2b7b9c2e87a5bdf96e332d175ffc1c571dae8f65b7fec49017945a94943de37a93aedfd877afdc1899801eaee10471ce2576c674b4af0",
        "",
        #"de78b326485187438d391801a6e78e3b7b4b8374f3d31aa756850551804b431d6c5c5514f584bfd70e090429e89dfa31e41945511dc156e9b98e9f1ae3d6a3cd",
      ],
    },
  )

pub const short_preimage =
  #"5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e"

pub const outgoing_short =
  Transfer {
    source_chain_id: 4294969111,
    source_bridge: #"4aef87004342594c30a2a2fad8792870a268c1b4443385fb19ec23865c9237af",
    source_token: #"4d2ab8e62f0605afbe30efe91fb5b2f1e0fb38b8aca210cd290db032f338a164",
    destination_chain_id: 1,
    destination_bridge: #"0000000000000000000000001b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b",
    destination_token: #"0000000000000000000000007070707070707070707070707070707070707070",
    nonce: 76280233071162803739787993431531803987840896104569635861484429804406541413945,
    depositor: #"306be80e3a259b30ffaae2e6198b3956fd23de8a04a2c9fcb2065b43a8efcc8b",
    recipient: #"000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    amount: 5000000,
    minimum_recipient_amount: 4900000,
    hashlock: #"4e3a9d31eb112c7ed475d5dbfa6ad39b91a1b5d7f2255c6511fea485eab80c7f",
    refund_after: 2000,
    burn_before: 3000,
  }

pub const outgoing_short_id =
  #"25bc49802e26d0a703780366cd58e30b89bfaea6326c428d37f0fcaa04d59d92"

pub const authorize_burn_short =
  Certificate {
    epoch: 1,
    valid_until: 5000,
    signatures_a: [],
    signatures_b: [
      #"6dc47036f5f519bd8901ffef789370b07b0bb5cff4b3dc2ee92e7fa6612696c40acf52660953fb1d67c95dbfdf409d19c66a10a1cad93d5c22da05296497ec3d",
      "",
      #"af3925805c8144942eccc439d28245812241be0e188cee7523d9ea227162967125640b886aba2708cdf7e07e840440b049f94e5c80dc45938be314234b9d5a4f",
    ],
  }

pub const many_keys =
  [
    #"0290a80db6eb294b9eab0b4e8ddfa3efe7263458ce2d07566df4e6c58868feef23",
    #"02545f13c023715040ea7d7701363c4285552b572eda6a27a20f458aaa1bbf1433",
    #"02c2c80f844b70599812d625460f60340e3e6f36054a14546e6dc25d47376bea9b",
    #"03f27cddeea945ef4047108936b531bb68957e1dc74ca938084632645c569f8346",
    #"039cf606744cf4b5f3fdf989d3f19fb2652d00cfe1d5fcd692a323ce11a28e7553",
    #"02b54d9afb4f81394d6604467edd323c314fb004d707db9cc0623833d9037c07df",
    #"0257488fa28742c6b25a493fd6060d936ea6280b0c742005abce98f5855ad82208",
    #"024a5f2b9f56c13dc77430ee6e589c05e56b71482e30faaf96c3af58d3e8e65bc6",
    #"03f1133cbe6be8bbc8dc8df2b8d75963c2d40ed616c758cdc84edbc5eb4899447d",
    #"03a83d1893ba454e96c9c91effca154cde3ff705cf3d8eb91010758152439f943f",
    #"0264e1b1969f9102977691a40431b0b672055dcf31163897d996434420e6c95dc9",
    #"022290006b8d17b03cfe370eeb9075043ec818a14cee53f767d44a3a5d1fb1dfa8",
    #"03033b2e76687744ed6c521bad3333dd37c602f8a7549e9ce7808fb7ea07ce08de",
    #"020bbba8d764098dc402ca9a53d9d22580a5a4f8a80adcdb140225a6e483cf4b80",
    #"0220f18f4c866d8a1cc2a3103317b4ac3189fbf30ff294a75c951473be45e4f294",
    #"02aa336dda311186a2a8dfaa5328fffedffca6476eed1fd8d69fbf74b955b3edc6",
    #"024d1623c944c9c716a0eb4c685e2a8b9d2df3465354643befd1444176d7b69a8b",
  ]

pub const refund_finalized =
  Certificate {
    epoch: 1,
    valid_until: 5000,
    signatures_a: [
      #"c5182e865631095cd8b98467a92aa727243bb2f6e24a63f0b7c7f37d5889d9273d658d6ba3c7e560ae6eec133830681feaf8bae95a95c54efa38e2bb2f7699e7",
      "",
      #"634d9fbbc203686c1386b15a02132a53b19acb14137a23338840ddccecaf927640689e0925006d40ccbe2ea7a6d5c7501ed1f6aaa36a44994f6ed367bc784eeb",
    ],
    signatures_b: [
      #"ad7804cfd8d673c859311499b53e59acb4b5ed8b3d5dd4f52294d19b7e5779d81eddccaf7b548c56cf3335d74438b2816fa98fda201d5d6473207d18915e59bd",
      "",
      #"1a3c43973660c6313e389b5f993d53c7fa9b5360975e3c072ec430ecab4f006c4589564cea51c7a31b74af059c2662a2e80a24476edc145b669b6542122cfebd",
    ],
  }

pub const evm_transfers =
  [
    (
      Transfer {
        source_chain_id: 4294969111,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 1,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 42,
        depositor: #"69df0b1e8e91789dca363d2524c193fccb63364fd7246c66de3d0964583df4b9",
        recipient: #"0000000000000000000000001111111111111111111111111111111111111111",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"91a22d43bcfb2a3ab9714a979a9d6467a85ceea4f2ad7291a09c4ec7f8a8d08a",
    ),
    (
      Transfer {
        source_chain_id: 4294969111,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 4294967444,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 115792089237316195423570985008687907853269984665640564039457584007913129639894,
        depositor: #"69df0b1e8e91789dca363d2524c193fccb63364fd7246c66de3d0964583df4b9",
        recipient: #"69df0b1e8e91789dca363d2524c193fccb63364fd7246c66de3d0964583df4b9",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"d3609509d274074315bda8e1e8818c5d337a55719fd4e1b8ab824219ac50a0d8",
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 4294969111,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 42,
        depositor: #"0000000000000000000000001111111111111111111111111111111111111111",
        recipient: #"69df0b1e8e91789dca363d2524c193fccb63364fd7246c66de3d0964583df4b9",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"c56d8231436dff2efb545ccad739ca0209d49357fa579e2e4b42f69686b1d7bf",
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 4294967444,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 42,
        depositor: #"0000000000000000000000001111111111111111111111111111111111111111",
        recipient: #"69df0b1e8e91789dca363d2524c193fccb63364fd7246c66de3d0964583df4b9",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"e7b81f621a4c976fbea98b6aac4fe89ac584edaa5bfd1f9a294bf3f915247a0c",
    ),
    (
      Transfer {
        source_chain_id: 1,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 4294967440,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 42,
        depositor: #"0000000000000000000000001111111111111111111111111111111111111111",
        recipient: #"0100000007000000000000003333333333333333333333333333333333333333",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"519bcb6b929ec4627d38ea17a6c491fc10f84385d63e1ec1f7c68b660daac315",
    ),
    (
      Transfer {
        source_chain_id: 4294967444,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 1,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 42,
        depositor: #"69df0b1e8e91789dca363d2524c193fccb63364fd7246c66de3d0964583df4b9",
        recipient: #"0000000000000000000000001111111111111111111111111111111111111111",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"9a00d687cc5b34bda1237594998631d63680f08f9aef5080d0b2ed60059d400a",
    ),
    (
      Transfer {
        source_chain_id: 4294967440,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 1,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 42,
        depositor: #"0100000007000000000000003333333333333333333333333333333333333333",
        recipient: #"0000000000000000000000001111111111111111111111111111111111111111",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"b3e44b8b89af73c68e8422b30fe5443407063055466ced70189f1672922cb258",
    ),
    (
      Transfer {
        source_chain_id: 4294967440,
        source_bridge: #"218d429842507faa3f502524d5db90248bffcf4a1ca03c00dcbe290fcd3c09df",
        source_token: #"d0b1cfec72da8099df99c6be4a98bd52740d99b12d3b0c988e4446426a035073",
        destination_chain_id: 4294967444,
        destination_bridge: #"858a5bbac7aa6bdee77034976a36613aada2e502fb8dc1ad59d4e8747586bc78",
        destination_token: #"fefbc125f43d7e10878abec852b313333fc378a19c217ddc54d72b20d9eba485",
        nonce: 6277101735386680763835789423207666416102355444459739545607,
        depositor: #"0100000007000000000000003333333333333333333333333333333333333333",
        recipient: #"69df0b1e8e91789dca363d2524c193fccb63364fd7246c66de3d0964583df4b9",
        amount: 1234567890,
        minimum_recipient_amount: 1200000000,
        hashlock: #"5681d3603fbeed110a0221a6eabd854fd6b84195c05b9b437e31c1d9ec536e97",
        refund_after: 1800000000,
        burn_before: 1800003600,
      },
      #"db8787afd88cd8fde55db8fa3dc2262b27fd1524fb3416de1d10fd39399adbed",
    ),
  ]

pub const evm_receipt =
  (
    Receipt {
      transaction_reference: #"bb2a99297e1d12a9b91d4f90d5dd4b160d93c84a9e3b4daa916fec14ec852e05",
      index: 3,
      block_number: 123456,
      block_hash: #"20b53acf0daefc8c6ad68c861fb3b543ca541abd101abc1edfcbf6606b838ef4",
    },
    #"999ad16e579c45246b3b3ea432ace2c7e8c8fbf005512489dffae1a0c78cb4d9",
    99000000,
    #"887d38c4ddf5609694d5eeb6bf0c6805966bb94d72cf316c76e5193a098e7df8",
  )

pub const evm_attestation =
  (
    4294967444,
    #"d1ad16b5a604f46dcf3e400a714d1c35d509b8cb88b84163face83439c1d8549",
    #"b483afd3f4caedc6eebf44246fe54e38c95e3179a5ec9ea81740eca5b482d12e",
    #"887d38c4ddf5609694d5eeb6bf0c6805966bb94d72cf316c76e5193a098e7df8",
    2,
    1900000000,
    #"d4d71c1466cec5460f9110f24ce02141db71224f9a8fadbe091423272bd5ae79",
  )
