import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

/// The MiniCPM5 that has experts, MiniCPM5-15B-A2.5B, which the library can't load yet. It calculates what
/// the one in Hugging Face's transformers does. The keys are the names in the files of the model.
final class MiniCPM5: Module, LLMModel {
    /// What config.json says about it.
    struct Configuration: Decodable {
        struct Positions: Decodable {
            let ropeTheta: Float
        }

        let vocabSize: Int
        let hiddenSize: Int
        let intermediateSize: Int
        let moeIntermediateSize: Int
        let numHiddenLayers: Int
        let numAttentionHeads: Int
        let numKeyValueHeads: Int
        let headDim: Int
        let nRoutedExperts: Int
        let nSharedExperts: Int
        let numExpertsPerTok: Int
        let firstKDenseReplace: Int
        let routedScalingFactor: Float
        let rmsNormEps: Float
        let ropeTheta: Float?
        /// Where newer versions of transformers write it.
        let ropeParameters: Positions?
    }

    private let model: Body
    @ModuleInfo(key: "lm_head") private var head: Linear

    init(_ configuration: Configuration) {
        model = Body(configuration)
        _head.wrappedValue = Linear(configuration.hiddenSize, configuration.vocabSize, bias: false)
    }

    /// Has the library load it like the models that it knows.
    static func register() async {
        await LLMModelFactory.shared.typeRegistry.registerModelType("minicpm5_moe") {
            MiniCPM5(try JSON.decode(Configuration.self, from: $0))
        }
    }

    var reasoningConfig: ReasoningConfig? { .thinkTagsWithEnableThinking }

    /// Only for training, but the library wants it of every model.
    var loraLayers: [Module] { model.layers }

    /// In the files that mlx-vlm converts, every name begins with this.
    func prepareCheckpoint(_ checkpoint: ModelCheckpoint) throws -> ModelCheckpoint {
        try checkpoint.mapNames(using: CheckpointNameMapping([.replacePrefix("language_model", with: "")]))
    }

    func newCache(parameters: GenerateParameters?) throws -> [any KVCache] {
        try model.layers.map { _ in try makeAttentionKVCache(parameters: parameters, start: .deferred) }
    }

    func callAsFunction(_ tokens: MLXArray, cache: [any KVCache]?) -> MLXArray {
        head(model(tokens, cache: cache))
    }

    /// The scores for every token of a long text would take half a gigabyte.
    func nextTokenLogits(
        _ input: LMInput.Text, cache: [any KVCache]?, state: LMOutput.State?
    ) -> LMOutput {
        LMOutput(logits: head(model(input.tokens, cache: cache)[0..., (-1)..., 0...]))
    }
}

private final class Body: Module {
    @ModuleInfo(key: "embed_tokens") var embedding: Embedding
    let layers: [Layer]
    let norm: RMSNorm

    init(_ configuration: MiniCPM5.Configuration) {
        _embedding.wrappedValue = Embedding(
            embeddingCount: configuration.vocabSize, dimensions: configuration.hiddenSize)
        layers = (0..<configuration.numHiddenLayers).map {
            Layer(configuration, hasExperts: $0 >= configuration.firstKDenseReplace)
        }
        norm = RMSNorm(dimensions: configuration.hiddenSize, eps: configuration.rmsNormEps)
    }

    func callAsFunction(_ tokens: MLXArray, cache: [any KVCache]?) -> MLXArray {
        var x = embedding(tokens)
        let mask = createAttentionMask(h: x, cache: cache?.first)
        for (index, layer) in layers.enumerated() {
            x = layer(x, mask: mask, cache: cache?[index])
        }
        return norm(x)
    }
}

private final class Layer: Module {
    @ModuleInfo(key: "self_attn") var attention: Attention
    let mlp: any UnaryLayer
    @ModuleInfo(key: "input_layernorm") var attentionNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var mlpNorm: RMSNorm

    init(_ configuration: MiniCPM5.Configuration, hasExperts: Bool) {
        let (width, eps) = (configuration.hiddenSize, configuration.rmsNormEps)
        _attention.wrappedValue = Attention(configuration)
        mlp = hasExperts
            ? Experts(configuration) : MLP(width: width, inner: configuration.intermediateSize)
        _attentionNorm.wrappedValue = RMSNorm(dimensions: width, eps: eps)
        _mlpNorm.wrappedValue = RMSNorm(dimensions: width, eps: eps)
    }

    func callAsFunction(
        _ x: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode, cache: (any KVCache)?
    ) -> MLXArray {
        let x = x + attention(attentionNorm(x), mask: mask, cache: cache)
        return x + mlp(mlpNorm(x))
    }
}

/// Every head has a gate, which decides how much of what it finds goes on.
private final class Attention: Module {
    @ModuleInfo(key: "q_proj") var queriesAndGates: Linear
    @ModuleInfo(key: "k_proj") var keys: Linear
    @ModuleInfo(key: "v_proj") var values: Linear
    @ModuleInfo(key: "o_proj") var output: Linear
    /// Numbers that each head works with.
    private let size: Int
    private let base: Float?

    init(_ configuration: MiniCPM5.Configuration) {
        size = configuration.headDim
        base = configuration.ropeTheta ?? configuration.ropeParameters?.ropeTheta
        let width = configuration.hiddenSize
        let all = configuration.numAttentionHeads * size
        let shared = configuration.numKeyValueHeads * size
        _queriesAndGates.wrappedValue = Linear(width, 2 * all, bias: false)
        _keys.wrappedValue = Linear(width, shared, bias: false)
        _values.wrappedValue = Linear(width, shared, bias: false)
        _output.wrappedValue = Linear(all, width, bias: false)
    }

    func callAsFunction(
        _ x: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode, cache: (any KVCache)?
    ) -> MLXArray {
        let (count, length) = (x.dim(0), x.dim(1))
        let start = cache?.offset ?? 0
        func positioned(_ y: MLXArray) -> MLXArray {
            RoPE(y, dimensions: size, traditional: false, base: base, scale: 1, offset: start)
        }
        // The gate of a head comes right after its query.
        let (queries, gates) = queriesAndGates.result(for: x)
            .reshaped(count, length, -1, 2 * size).split(axis: -1)
        let found = attentionWithCacheUpdate(
            queries: positioned(queries.transposed(0, 2, 1, 3)),
            keys: positioned(keys.result(for: x).reshaped(count, length, -1, size).transposed(0, 2, 1, 3)),
            values: values.result(for: x).reshaped(count, length, -1, size).transposed(0, 2, 1, 3),
            cache: cache, scale: 1 / Float(size).squareRoot(), mask: mask)
        return output.result(for: (found.transposed(0, 2, 1, 3) * sigmoid(gates)).reshaped(count, length, -1))
    }
}

private final class MLP: Module, UnaryLayer {
    @ModuleInfo(key: "gate_proj") var gate: Linear
    @ModuleInfo(key: "up_proj") var up: Linear
    @ModuleInfo(key: "down_proj") var down: Linear

    init(width: Int, inner: Int) {
        _gate.wrappedValue = Linear(width, inner, bias: false)
        _up.wrappedValue = Linear(width, inner, bias: false)
        _down.wrappedValue = Linear(inner, width, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        down.result(for: compiledSiluProduct(gate.result(for: x), up.result(for: x)))
    }
}

/// Many small layers. A few of them are chosen for each token, and one works on all.
private final class Experts: Module, UnaryLayer {
    @ModuleInfo(key: "gate") var router: Router
    @ModuleInfo(key: "switch_mlp") var experts: SwitchGLU
    @ModuleInfo(key: "shared_experts") var shared: MLP

    init(_ configuration: MiniCPM5.Configuration) {
        let (width, inner) = (configuration.hiddenSize, configuration.moeIntermediateSize)
        _router.wrappedValue = Router(configuration)
        _experts.wrappedValue = SwitchGLU(
            inputDims: width, hiddenDims: inner, numExperts: configuration.nRoutedExperts)
        _shared.wrappedValue = MLP(width: width, inner: inner * configuration.nSharedExperts)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let (chosen, weights) = router(x)
        return weightedExpertSum(experts(x, chosen), weights).asType(x.dtype) + shared(x)
    }
}

/// Chooses the experts for each token, and how much each of them counts.
private final class Router: Module {
    let weight: MLXArray
    @ParameterInfo(key: "e_score_correction_bias") var correction: MLXArray
    private let count: Int
    private let scale: Float

    init(_ configuration: MiniCPM5.Configuration) {
        weight = MLXArray.zeros([configuration.nRoutedExperts, configuration.hiddenSize])
        _correction.wrappedValue = MLXArray.zeros([configuration.nRoutedExperts])
        count = configuration.numExpertsPerTok
        scale = configuration.routedScalingFactor
    }

    func callAsFunction(_ x: MLXArray) -> (experts: MLXArray, weights: MLXArray) {
        // The corrections of a layer lie around 200 and differ by less than 1. In bfloat16 nearly all of them
        // would be the same.
        let scores = sigmoid(matmul(x.asType(.float32), weight.asType(.float32).T))
        let experts = argPartition(-(scores + correction), kth: count - 1, axis: -1)[.ellipsis, ..<count]
        let weights = takeAlong(scores, experts, axis: -1)
        return (experts, weights / weights.sum(axis: -1, keepDims: true) * scale)
    }
}

extension Linear {
    /// What it makes of `x`, in the same type. When quantized, it can have scales in float32, and then all
    /// that follows would be too. What the model remembers of a conversation would take twice the memory.
    fileprivate func result(for x: MLXArray) -> MLXArray { self(x).asType(x.dtype) }
}
