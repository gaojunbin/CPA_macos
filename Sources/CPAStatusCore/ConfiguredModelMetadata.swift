import Foundation

/// Reads model metadata from config entries without retaining credential payloads.
enum ConfiguredModelMetadata {
    static func definitions(
        _ mappings: [Any]?,
        type: String,
        ownedBy: String,
        useUpstreamName: Bool
    ) -> [CPAModelDefinition] {
        (mappings ?? []).compactMap { raw in
            guard let model = raw as? [String: Any],
                  let name = firstString(model["name"])
            else { return nil }
            let alias = firstString(model["alias"]) ?? name
            var payload: [String: Any] = [
                "id": alias,
                "type": type,
                "owned_by": ownedBy,
                "display_name": firstString(model["display-name"], model["display_name"], model["displayName"])
                    ?? (useUpstreamName ? name : alias)
            ]
            if let length = integerValue(model["max-context-length"]), length > 0 {
                payload["context_length"] = length
            }
            if let thinking = firstDictionary(model["thinking"]) {
                payload["thinking"] = thinking
            }
            for (configKey, responseKey) in [
                ("input-modalities", "supported_input_modalities"),
                ("output-modalities", "supported_output_modalities")
            ] {
                if let modalities = firstArray(model[configKey]) {
                    payload[responseKey] = modalities.compactMap { firstString($0)?.lowercased() }
                }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
            return try? JSONDecoder().decode(CPAModelDefinition.self, from: data)
        }
    }

    /// Finds the channel catalog entry for a configured upstream name, mirroring the
    /// server's `LookupStaticModelInfoByChannel` without its "(thinking)" suffix.
    static func catalogModel(
        upstreamName: String,
        channel: String,
        in catalog: [CPAModelDefinition]
    ) -> CPAModelDefinition? {
        for candidate in catalogIDs(upstreamName: upstreamName, channel: channel) {
            if let model = catalog.first(where: { $0.id == candidate }) { return model }
        }
        return nil
    }

    private static func catalogIDs(upstreamName: String, channel: String) -> [String] {
        let name = removingThinkingSuffix(upstreamName)
        var ids = [name]
        let qualified = name.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        if qualified.count == 2, qualified[0].lowercased() == channel {
            ids += [String(qualified[1]), qualified[1].lowercased()]
        }
        if channel == "claude", name.hasPrefix("claude-") {
            ids += claudeFamilyIDs(name)
        }
        return ids
    }

    private static func removingThinkingSuffix(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return name }
        let base = name[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? name : base
    }

    /// A Claude variant may add a "[...]" context suffix and a "-YYYYMMDD" date.
    private static func claudeFamilyIDs(_ name: String) -> [String] {
        var ids: [String] = []
        var base = name
        if name.hasSuffix("]"), let open = name.firstIndex(of: "[") {
            base = String(name[..<open])
            ids.append(base)
        }
        if let date = base.range(of: "-[0-9]{8}$", options: .regularExpression) {
            ids.append(String(base[..<date.lowerBound]))
        }
        return ids
    }
}

extension CPAModelDefinition {
    /// The server fills modalities that a config entry omits from the channel catalog.
    func inheritingModalities(from catalogModel: CPAModelDefinition?) -> CPAModelDefinition {
        guard let catalogModel else { return self }
        return CPAModelDefinition(
            id: id,
            displayName: displayName,
            type: type,
            ownedBy: ownedBy,
            description: description,
            contextLength: contextLength,
            maxCompletionTokens: maxCompletionTokens,
            supportedInputModalities: supportedInputModalities.isEmpty
                ? catalogModel.supportedInputModalities : supportedInputModalities,
            supportedOutputModalities: supportedOutputModalities.isEmpty
                ? catalogModel.supportedOutputModalities : supportedOutputModalities,
            supportsWebSearch: supportsWebSearch,
            thinking: thinking
        )
    }

    /// Prefix registration changes the ID while preserving all capability metadata.
    func withID(_ id: String) -> CPAModelDefinition {
        CPAModelDefinition(
            id: id,
            displayName: displayName,
            type: type,
            ownedBy: ownedBy,
            description: description,
            contextLength: contextLength,
            maxCompletionTokens: maxCompletionTokens,
            supportedInputModalities: supportedInputModalities,
            supportedOutputModalities: supportedOutputModalities,
            supportsWebSearch: supportsWebSearch,
            thinking: thinking
        )
    }
}
