extension HubModel {
  /// Qwen3.5 0.8B, 4-bit, on MLX (Apache-2.0): the default cleanup, `MLX_CLEANUP_DEFAULT` in v2t/backends.py. Only the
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
}
