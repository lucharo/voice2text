extension HubModel {
  /// v2t's own cleanup, Qwen3.5 0.8B fine-tuned for the casual prompt, 4-bit, on MLX (Apache-2.0): the default,
  /// `MLX_CLEANUP_DEFAULT` in v2t/backends.py. Only the files it runs from, as uploaded from the training run.
  public static let v2tCleanup = HubModel(
    repo: "lucharo/v2t-cleanup-0.8B-4bit", revision: "937837d886600bcb5d855f8e8a01ac579c889446",
    files: [
      File("chat_template.jinja", 7_755, "0ef09f214eaa6d9bca297988afc1454b5827b2c7"),
      File("config.json", 2_625, "bc46b2d9e34e9279a09f4c02eea8fdc968a7a936"),
      File("model.safetensors", 424_026_904, "ed860cc06fde25d366297ac61ba13193638008b9b5ed9a4181c080daece101ec"),
      File("tokenizer.json", 19_989_339, "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
      File("tokenizer_config.json", 1_502, "14e7c409ce2deb1d394bb5059a06553d7beb1e34"),
    ])

  /// Qwen3.5 0.8B, 4-bit, on MLX (Apache-2.0): the default from #129 to #253, `MLX_CLEANUP_SMALL`. Only the
  /// files it runs from, of huggingface.co/api/models/mlx-community/Qwen3.5-0.8B-4bit/tree/main, 23 Dec 2026.
  public static let qwen35 = HubModel(
    repo: "mlx-community/Qwen3.5-0.8B-4bit", revision: "da28692b5f139cb0ec58a356b437486b7dac7462",
    files: [
      File("chat_template.jinja", 7_755, "0ef09f214eaa6d9bca297988afc1454b5827b2c7"),
      File("config.json", 3_112, "f2a232ff3224989be3b1a4db407475dbef3247f6"),
      File("model.safetensors", 625_229_487, "f5a0d9dd3efa73510542a8023d610ff26be2b4b020d181cfc4bedaa1fcc5dd9e"),
      File("tokenizer.json", 19_989_343, "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"),
      File("tokenizer_config.json", 1_139, "a068e2468cff426a9b105006e74e044030a6faf4"),
    ])

  /// Qwen3.5 2B and 4B, for those who pick them: `MLX_CLEANUP_BALANCED` and `MLX_CLEANUP_QUALITY`, as `qwen35`.
  public static let qwen35_2B = HubModel(
    repo: "mlx-community/Qwen3.5-2B-4bit", revision: "674aaa7240b91e8012fcad5d791b7dfe5ba90207",
    files: [
      File("chat_template.jinja", 7_755, "0ef09f214eaa6d9bca297988afc1454b5827b2c7"),
      File("config.json", 3_113, "6d901903a287e72c3677c1f8242a9f30c39dd117"),
      File("model.safetensors", 1_722_271_785, "713fe7e5d3c3965f7106b0d0ee17615f7869c23c8d327996df8c1196fbcf07d5"),
      File("tokenizer.json", 19_989_343, "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"),
      File("tokenizer_config.json", 1_139, "a068e2468cff426a9b105006e74e044030a6faf4"),
    ])
  public static let qwen35_4B = HubModel(
    repo: "mlx-community/Qwen3.5-4B-4bit", revision: "0e7ffd5c629ef7719d4cbc04069232580bfa9d9c",
    files: [
      File("chat_template.jinja", 7_756, "a585dec894e63da457d9440ec6aa7caa16d20860"),
      File("config.json", 3_366, "cb3e1a878a5c4a0505e0c9967da45820b2ca6bd3"),
      File("model.safetensors", 3_034_300_695, "5fb9acd0246866381cf8c5c354c6db1019f6498eec4ccb4f5edcc71ffeacb2db"),
      File("tokenizer.json", 19_989_343, "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"),
      File("tokenizer_config.json", 1_139, "a068e2468cff426a9b105006e74e044030a6faf4"),
    ])

  /// Qwen3-ASR 1.7B, 8-bit, on MLX (Apache-2.0): `QWEN_ASR_DEFAULT` in v2t/backends.py. Only the files it runs from, of
  /// huggingface.co/api/models/mlx-community/Qwen3-ASR-1.7B-8bit/tree/main, 23 Dec 2026.
  public static let qwenASR = HubModel(
    repo: "mlx-community/Qwen3-ASR-1.7B-8bit", revision: "a8379a2e2f9e313c9292cdf1af4055ab56d50d55",
    files: [
      File("config.json", 7_188, "888cc7fae19ea9ede543b1ae82e9c78aa06104ca"),
      File("merges.txt", 1_671_853, "31349551d90c7606f325fe0f11bbb8bd5fa0d7c7"),
      File("model.safetensors", 2_463_307_541, "bf304b009cc7eca79283056f787b44c952d24ac22cec787b39732bba3c23c13c"),
      File("tokenizer_config.json", 12_487, "b93109843922a40c6654c5449d3bf95372267c66"),
      File("vocab.json", 2_776_833, "4783fe10ac3adce15ac8f358ef5462739852c569"),
    ])

  /// Parakeet v3 on Core ML (CC-BY-4.0), the files `coreml.FILES` names in v2t/coreml.py. From
  /// huggingface.co/api/models/FluidInference/parakeet-tdt-0.6b-v3-coreml/tree/main?recursive=true, 23 Dec 2026.
  public static let parakeet = HubModel(
    repo: "FluidInference/parakeet-tdt-0.6b-v3-coreml", revision: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
    files: [
      File("Decoder.mlmodelc/analytics/coremldata.bin", 243, "4238c4e81ecd0dc94bd7dfbb60f7e2cc824107c1ffe0387b8607b72833dba350"),
      File("Decoder.mlmodelc/coremldata.bin", 554, "18647af085d87bd8f3121c8a9b4d4564c1ede038dab63d295b4e745cf2d7fb99"),
      File("Decoder.mlmodelc/metadata.json", 3_427, "781350d40ed83511afc3bc31a804e6a543e69d04"),
      File("Decoder.mlmodelc/model.mil", 13_110, "95328ba81ca8dceb16c039e62f1a7d447ede43c2"),
      File("Decoder.mlmodelc/weights/weight.bin", 23_604_992, "48adf0f0d47c406c8253d4f7fef967436a39da14f5a65e66d5a4b407be355d41"),
      File("Encoder_v2.mlmodelc/analytics/coremldata.bin", 243, "af98d71151609799efbbffc00112fcba4bd91adf0b01135a982c574e91822f9c"),
      File("Encoder_v2.mlmodelc/coremldata.bin", 478, "70628bd4fd25fb554cc0cebc31356723930c885480132bf3ecd1b5dbe71dd0a2"),
      File("Encoder_v2.mlmodelc/model.mil", 1_002_653, "af2fb4d2179bdff0eb165993269a8a40eeae6580"),
      File("Encoder_v2.mlmodelc/weights/weight.bin", 594_211_328, "8d2c79e15a4545e08fe3a21fe741e42b8bf24329db81de8fdfacd92388ea5a66"),
      File("JointDecisionv3.mlmodelc/analytics/coremldata.bin", 243, "26def4bf73dd56d29dee21c8ef97cb8969e62f6120ed1adc91e46828e2737b6c"),
      File("JointDecisionv3.mlmodelc/coremldata.bin", 521, "f5fc08b741400f0088492c9e839418b1e18522f19cba28d361dd030c5f398342"),
      File("JointDecisionv3.mlmodelc/metadata.json", 3_453, "0461ef9e55ba8e8ba0d2cb33b6e1a031b0d481d7"),
      File("JointDecisionv3.mlmodelc/model.mil", 11_775, "0a80fde4b1ec61093a03fc0fc3431172db34a4d2"),
      File("JointDecisionv3.mlmodelc/weights/weight.bin", 12_642_764, "4e0e63d840032f7f07ddb1d64446051166281e5491bf22da8a945c41f6eedb3e"),
      File("Preprocessor.mlmodelc/analytics/coremldata.bin", 243, "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
      File("Preprocessor.mlmodelc/coremldata.bin", 486, "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
      File("Preprocessor.mlmodelc/metadata.json", 2_841, "06162c58cf2f5343a0e60f36f843bcdf3cc58527"),
      File("Preprocessor.mlmodelc/model.mil", 28_181, "f987e2479228436c49189aa47edb376db74dcff5"),
      File("Preprocessor.mlmodelc/weights/weight.bin", 491_072, "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
      File("parakeet_v3_vocab.json", 151_122, "c684822ec3b671ebc449c433a7012398d39b8bb0"),
    ])

  /// Bark 3.0 Pro on Core ML (CC-BY-4.0), its encoder in 8 bits: the models v2t/coreml.py builds in `bark_pro_folder()`,
  /// ready made. English only, macOS 15 on. From
  /// huggingface.co/api/models/lucharo/underdog-bark-3.0-pro-coreml-int8/tree/main?recursive=true, 23 Dec 2026.
  public static let bark = HubModel(
    repo: "lucharo/underdog-bark-3.0-pro-coreml-int8", revision: "c1c79563413aff979c0e48771d597903ebf3b6d4",
    files: [
      File("Decoder.mlmodelc/analytics/coremldata.bin", 243, "e2c3770dddaabf85959b0e8faa1347eef2ad5878eed1849a99513cbb87f2243d"),
      File("Decoder.mlmodelc/coremldata.bin", 496, "54c1a48ab1e7630539bf93167c5d215c1497aefad7b23dcb2fcb754a55a76a96"),
      File("Decoder.mlmodelc/model.mil", 13_106, "d9ad011f9643656b80a9d1493ce347ef7afed206"),
      File("Decoder.mlmodelc/weights/weight.bin", 23_604_992, "b6bfa9053e8e20d1e80a7522ddba5c66e2c8c77cfc956d4ebccf749baf4d3d69"),
      File("Encoder_v2.mlmodelc/analytics/coremldata.bin", 243, "851f4451157f19aed3def78af4f161ae28cddf2cffb7daa02aca3c949e88de57"),
      File("Encoder_v2.mlmodelc/coremldata.bin", 352, "80c15d4d0baa2929facffb0abd39aaa20d21e3fcb76d8fcc24c31d3b85cc4db0"),
      File("Encoder_v2.mlmodelc/model.mil", 1_598_852, "a64066b11b2dd9d21d8f206e61e1401eba7224b9"),
      File("Encoder_v2.mlmodelc/weights/weight.bin", 599_158_098, "05baec20ab569a328e6d01c7872ed4b94d63ce75938649b5d1ba4cd8bb5f2691"),
      File("JointDecisionv3.mlmodelc/analytics/coremldata.bin", 243, "0621ea4f318fb012c592583314019d0aa20845cd979a7a33c021d4e6bb7bcefd"),
      File("JointDecisionv3.mlmodelc/coremldata.bin", 475, "68f5b922167086eff1b94116376fca97e08dad22d6e8b9e232bafd6678213603"),
      File("JointDecisionv3.mlmodelc/model.mil", 9_719, "ed2221cb76a65f96c24653e516254ec416afff51"),
      File("JointDecisionv3.mlmodelc/weights/weight.bin", 12_642_764, "90257de4d4582921c31db6efe9668017274b7c4cfdfe5aac9b9183233f7a9bdd"),
      File("Preprocessor.mlmodelc/analytics/coremldata.bin", 243, "60a628c0407d99f16e0b4174a986c44f29d068c25c30c0dd791ec065237f7030"),
      File("Preprocessor.mlmodelc/coremldata.bin", 449, "d4c77473b5f7c5189ab41ec4ee9d23686acc36839f7fadd1cf6a9ed34cb754a3"),
      File("Preprocessor.mlmodelc/model.mil", 22_048, "6fbe731a23f47e50a23421c544d8843dd424f9b4"),
      File("Preprocessor.mlmodelc/weights/weight.bin", 1_184_512, "7a31e2bd311bfa97ea3fe73d4a6c029824327a71590397bd8784089a88754a77"),
      File("parakeet_v3_vocab.json", 143_080, "35808bc2ec37f995050956dd92de791a8ca3eeeb"),
    ])
}
