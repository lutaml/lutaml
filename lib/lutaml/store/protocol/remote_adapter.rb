# frozen_string_literal: true

module Lutaml
  module Store
    module Protocol
      # The remote-adapter contract: the abstract interface any remote
      # store endpoint must satisfy. Adapter symmetry is the contract —
      # the local store and the remote expose the same operations, and the
      # transport carries no semantics.
      #
      # The HTTP mapping (api.relaton.org is the first implementation):
      #
      #   get(key)                   GET     -> 200 body | 404
      #   get(key, if_changed: d)    GET If-None-Match: d -> 304 => nil
      #   put(key, value)            PUT     -> 200/201
      #   put_if_unchanged(k, v, d)  PUT If-Match: d (If-None-Match: * when d
      #                              is nil) -> 412 => ConflictError
      #   set(key, value, if_unchanged: d)  the conditional put
      #   delete(key)                DELETE  -> 204 | 404
      #   digest(key)                HEAD    -> ETag (the digest)
      #   journal(since: seq)        GET journal?since=seq -> NDJSON lines
      #   generation                 the journal's generation marker
      #
      # Subclasses implement the methods below; this base raises.
      class RemoteAdapter < Adapter::Base
        def get(key, if_changed: nil)
          raise NotImplementedError, "#{self.class}#get"
        end

        def set(key, value, if_unchanged: nil)
          raise NotImplementedError, "#{self.class}#set"
        end

        def put_if_unchanged(key, value, digest)
          raise NotImplementedError, "#{self.class}#put_if_unchanged"
        end

        def digest(key)
          raise NotImplementedError, "#{self.class}#digest"
        end

        def journal(since: 0)
          raise NotImplementedError, "#{self.class}#journal"
        end

        def generation
          raise NotImplementedError, "#{self.class}#generation"
        end
      end
    end
  end
end
