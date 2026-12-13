require "active_storage/service/s3_service"

class ActiveStorage::Service::SupabasePhotoService < ActiveStorage::Service::S3Service
  def initialize(endpoint: nil, **options)
    super(endpoint: endpoint, **options.merge(credentials: SupabasePhotoCredentials.new(endpoint: endpoint)))
  end
end
