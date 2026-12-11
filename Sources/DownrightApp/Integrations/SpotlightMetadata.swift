import CoreSpotlight
import DownrightSpotlightMetadata
import Foundation
import UniformTypeIdentifiers

public typealias SpotlightMetadataKey = DownrightSpotlightMetadata.SpotlightMetadataKey
public typealias SpotlightMetadata = DownrightSpotlightMetadata.SpotlightMetadata
public typealias SpotlightMetadataImporter = DownrightSpotlightMetadata.SpotlightMetadataImporter

@available(macOS 14.0, *)
public enum SpotlightIndexer {
    public static func indexOpenedDocument(at url: URL, metadata: SpotlightMetadata? = nil) {
        guard SpotlightMetadataImporter.accepts(url) else { return }
        DispatchQueue.global(qos: .utility).async {
            guard let metadata = metadata ?? (try? SpotlightMetadataImporter.metadata(at: url)),
                  let contentType = UTType(metadata.contentType)
            else { return }

            let attributes = CSSearchableItemAttributeSet(contentType: contentType)
            attributes.title = metadata.title
            attributes.textContent = metadata.textContent
            attributes.keywords = metadata.keywords
            attributes.contentURL = url
            attributes.kind = "Markdown document"

            let item = CSSearchableItem(
                uniqueIdentifier: url.standardizedFileURL.path,
                domainIdentifier: "com.ezzy.downright.documents",
                attributeSet: attributes
            )
            CSSearchableIndex.default().indexSearchableItems([item])
        }
    }
}
