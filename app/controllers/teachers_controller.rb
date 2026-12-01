# frozen_string_literal: true

# TODO: These belong in a separate file.
require "smarter_csv"
require "csv_process"
require "activerecord-import"

class TeachersController < ApplicationController
  include SchoolParams
  include CsvProcess

  CONTACT_EMAIL = "contact@bjc.berkeley.edu"

  # Authorization runs before any record is loaded, so a failed lookup can't be
  # used to probe which teacher ids exist.
  before_action :require_login, except: [:new, :create]
  before_action :require_admin, only: [:validate, :deny, :destroy, :index, :show, :search, :import, :request_info,
                                       :sync_mailbluster, :sync_all_mailbluster]
  before_action :require_edit_permission, only: [:edit, :update, :resend_welcome_email, :upload_file, :remove_file]
  before_action :load_pages, only: [:new, :create, :edit, :update]
  before_action :load_teacher, except: [:new, :index, :create, :import, :search, :sync_all_mailbluster]

  rescue_from ActiveRecord::RecordNotUnique, with: :deny_access

  # Pages which are publicly visible.
  layout "page_with_sidebar", only: [:new, :edit, :update]

  def index
    respond_to do |format|
      format.html {
        @all_teachers = Teacher.eager_load(:email_addresses, :school).where(admin: false)
        @admins = Teacher.eager_load(:email_addresses, :school).where(admin: true)
      }
      format.csv { send_data Teacher.csv_export, filename: "teachers-#{Date.today}.csv" }
    end
  end

  def show
    @all_teachers_except_current = Teacher.preload(:email_addresses, :school).where.not(id: @teacher.id)
    @school = @teacher.school
    @status = is_admin? ? "Admin" : "Teacher"
  end

  def new
    ordered_schools
    @teacher = Teacher.new
    @teacher.school = School.new
    @school = @teacher.school # maybe delegate this
    @readonly = false
    if omniauth_data.present?
      email_data = { email: omniauth_data.delete("email"), primary: true }
      @teacher.assign_attributes(omniauth_data)
      @teacher.email_addresses.build(email_data)
    end
  end

  def create
    return if redirect_existing_account


    load_school
    if @school.new_record?
      return unless params[:school]
      @school = School.new(school_params)
      unless @school.save
        flash[:alert] = "An error occurred: #{@school.errors.full_messages.join(', ')}"
        render "new" && return
      end
    end

    @teacher = Teacher.new(teacher_params)
    @teacher.email_addresses.build(email: primary_email_param, primary: true)

    @teacher.try_append_ip(request.remote_ip)
    @teacher.session_count += 1
    @teacher.school = @school
    if @teacher.save
      @teacher.not_reviewed!
      flash[:success] = "Thanks for signing up for BJC, #{@teacher.first_name}! You'll hear from us shortly. Your email address is: #{@teacher.primary_email}."
      TeacherMailer.form_submission(@teacher).deliver_now
      TeacherMailer.teacher_form_submission(@teacher).deliver_now
      redirect_to root_path
    else
      flash.now[:alert] = "An error occurred: #{@teacher.errors.full_messages.join(', ')}"
      render "new"
    end
  end

  def edit
    ordered_schools
    @school = @teacher.school
    @status = is_admin? ? "Admin" : "Teacher"
    @readonly = !is_admin?
  end

  def remove_file
    file_attachment = @teacher.files.find(params[:file_id])
    file_attachment.purge
    flash[:notice] = "File was successfully removed"
    redirect_back fallback_location: teacher_path(@teacher)
  end

  def upload_file
    @teacher.files.attach(params[:file])
    redirect_back fallback_location: teacher_path(@teacher), notice: "File was successfully uploaded"
  end

  def update
    if @teacher.denied? && !is_admin?
      redirect_to root_path, alert: "Your application has been denied, so your information can't be updated. If you have questions, please email #{CONTACT_EMAIL}."
      return
    end

    load_school
    ordered_schools

    primary_email = primary_email_param

    @teacher.assign_attributes(teacher_params)

    update_primary_email(primary_email)
    if teacher_params[:school_id].present?
      @teacher.school = @school
    else
      @school.update(school_params) if school_params
      unless @school.save
        flash.now[:alert] = "An error occurred: #{@school.errors.full_messages.join(', ')}"
        render "edit" && return
      end
      @teacher.school = @school
    end

    valid_school = update_school_through_teacher
    return if !valid_school

    attach_new_files_if_any
    send_email_if_application_status_changed_and_email_resend_enabled

    if fail_to_update
      return
    end

    # Only after a successful save, so MailBluster never sees a status the DB rejected.
    sync_to_mailbluster_if_status_changed

    if !@teacher.validated? && !current_user.admin?
      TeacherMailer.form_submission(@teacher).deliver_now
      TeacherMailer.teacher_form_submission(@teacher).deliver_now
    end

    if is_admin?
      redirect_to teacher_path(@teacher), notice: "Saved #{@teacher.full_name}"
    else
      @teacher.try_append_ip(request.remote_ip)
      redirect_to edit_teacher_path(@teacher), notice: "Successfully updated your information"
    end
  end

  def send_email_if_application_status_changed_and_email_resend_enabled
    if @teacher.application_status_changed? && params[:skip_email] == "No"
      case @teacher.application_status
      when "validated"
        TeacherMailer.welcome_email(@teacher).deliver_now
      when "denied"
        TeacherMailer.deny_email(@teacher, params[:request_reason]).deliver_now
      when "info_needed"
        TeacherMailer.request_info_email(@teacher, params[:request_reason]).deliver_now
      end
    end
  end

  def sync_to_mailbluster_if_status_changed
    return unless MailblusterService.configured?
    return unless @teacher.saved_change_to_application_status?

    if @teacher.validated?
      MailblusterService.create_or_update_lead(@teacher)
    elsif @teacher.application_status_before_last_save == "validated"
      # If teacher was validated but status changed away, update MailBluster
      # to mark them as unsubscribed
      MailblusterService.create_or_update_lead(@teacher)
    end
  end

  def request_info
    @teacher.info_needed!
    if !params[:skip_email].present?
      TeacherMailer.request_info_email(@teacher, params[:request_reason]).deliver_now
    end
    redirect_to root_path
  end

  def validate
    @teacher.validated!
    TeacherMailer.welcome_email(@teacher).deliver_now
    MailblusterService.create_or_update_lead(@teacher) if MailblusterService.configured?
    redirect_to root_path
  end

  def deny
    @teacher.denied!
    if !params[:skip_email].present?
      TeacherMailer.deny_email(@teacher, params[:denial_reason]).deliver_now
    end
    redirect_to root_path
  end

  def destroy
    if MailblusterService.configured? && @teacher.primary_email.present?
      MailblusterService.delete_lead(@teacher.primary_email)
    end
    @teacher.destroy!
    flash[:info] = "Deleted #{@teacher.full_name} successfully."
    redirect_to teachers_path
  end

  def resend_welcome_email
    if @teacher.validated? || @is_admin
      flash[:success] = "Welcome email resent successfully!"
      TeacherMailer.welcome_email(@teacher).deliver_now
    else
      flash[:alert] = "Error resending welcome email. Please ensure that your account has been validated by an administrator."
    end
    redirect_back(fallback_location: dashboard_path)
  end

  def import
    csv_file = params[:file]
    teacher_hash_array = SmarterCSV.process(csv_file)
    csv_import_summary_hash = process_record(teacher_hash_array)
    add_flash_message(csv_import_summary_hash)
    redirect_to teachers_path
  end

  def sync_mailbluster
    unless MailblusterService.configured?
      redirect_to teacher_path(@teacher), alert: "MailBluster API key is not configured."
      return
    end

    result = MailblusterService.sync_teacher(@teacher)
    if result[:success]
      redirect_to teacher_path(@teacher), notice: "Successfully synced #{@teacher.full_name} to MailBluster."
    else
      redirect_to teacher_path(@teacher), alert: "Failed to sync #{@teacher.full_name} to MailBluster. #{result[:error]}"
    end
  end

  def sync_all_mailbluster
    unless MailblusterService.configured?
      redirect_to teachers_path, alert: "MailBluster API key is not configured."
      return
    end

    results = MailblusterService.sync_all_teachers
    flash[:notice] = "MailBluster sync complete: #{results[:synced]} synced, #{results[:failed]} failed, #{results[:skipped]} skipped."
    if results[:errors].any?
      flash[:alert] = "Errors: #{results[:errors].first(5).join('; ')}"
    end
    redirect_to teachers_path
  end

  private
  def load_teacher
    @teachers = Teacher.all
    @teacher ||= Teacher.find(params[:id])
  end

  def deny_access
    redirect_to new_teacher_path, alert: "Email address or Snap username already in use. Please use a different email or Snap username."
  end

  # Signing up never updates an existing record. Returns true when it has
  # redirected, in which case #create must stop.
  #  * A logged in teacher already has an account, so they are sent to edit it.
  #  * Otherwise, if the email is already on file, a visitor is sent to log in
  #    and an admin is sent to the teacher who has that email.
  def redirect_existing_account
    if logged_in? && !is_admin?
      redirect_to edit_teacher_path(current_user), notice: "You already have an account. You can update your information here."
      return true
    end

    existing = existing_teacher
    return false if existing.nil?

    if is_admin?
      redirect_to edit_teacher_path(existing), alert: "#{existing.full_name} already has an account with the email '#{primary_email_param}'."
    else
      # Echo the address that was typed in, not the one on file, so this
      # can't be used to look up a teacher's primary email from another one.
      # Editing needs a login first; once they log in they land on their own edit page.
      session[:edit_on_login] = true
      redirect_to login_path, notice: "An account with the email '#{primary_email_param}' already exists. Please log in to update your information."
    end
    true
  end

  def existing_teacher
    return if primary_email_param.blank?
    EmailAddress.find_by(email: primary_email_param.strip.downcase)&.teacher
  end

  def update_school_through_teacher
    if !teacher_params[:school_id].present?
      @school.update(school_params) if school_params
      unless @school.save
        flash[:alert] = "An error occurred: #{@school.errors.full_messages.join(', ')}"
        render "new"
        return false
      end
    end
    @teacher.school = @school
    true
  end

  def fail_to_update
    if @teacher.admin_attributes_changed? && !is_admin?
      flash.now[:alert] = "You can't change your email or Snap! username yourself. To change either one, please email #{CONTACT_EMAIL}."
      render "edit"
      return true
    elsif !@teacher.save
      flash.now[:alert] = "Your changes could not be saved: #{@teacher.errors.full_messages.to_sentence}."
      render "edit"
      return true
    end
    false
  end

  def load_school
    if teacher_params[:school_id].present?
      @school ||= School.find(teacher_params[:school_id])
    end
    @school ||= School.find_or_create_by(**unique_school_params)
  end

  def attach_new_files_if_any
    more_files = params.require(:teacher).permit(more_files: [])[:more_files]
    more_files&.each do |file|
      @teacher.files.attach(file)
    end
  end

  def teacher_params
    # more_files is intentionally not mass-assignable: uploads sent under that
    # name belong in the files collection and are attached explicitly by
    # attach_new_files_if_any.
    teacher_attributes = [:first_name, :last_name, :status, :snap,
                          :more_info, :verification_notes, :personal_website, :education_level, :school_id, { languages: [] }]
    # Only the signup form submits teacher[files]; on update, assigning files
    # would replace the existing attachment set, and attachments are managed
    # through the dedicated upload_file/remove_file actions instead.
    teacher_attributes << { files: [] } if action_name == "create"
    # application_status is the only admin-only teacher attribute; request_reason
    # and skip_email are submitted as top-level params (see #update et al.), not
    # nested under :teacher, and are not model attributes.
    admin_attributes = [:application_status]
    teacher_attributes.push(*admin_attributes) if is_admin?

    params.require(:teacher).permit(*teacher_attributes)
  end

  # The signup/edit forms submit the primary email outside the teacher hash;
  # permit it explicitly rather than reading raw params.
  def primary_email_param
    params.fetch(:email, ActionController::Parameters.new).permit(:primary)[:primary]
  end

  def omniauth_data
    @omniauth_data ||= session[:auth_data]&.slice("first_name", "last_name", "email")
  end

  def ordered_schools
    if params[:id].present?
      load_teacher
      @ordered_schools ||= [@teacher.school] +
        School.all.order(:name).reject { |s| s.id == @teacher.school_id }
    else
      @ordered_schools ||= School.all.order(:name)
    end
  end

  def load_pages
    @pages ||= Page.where(viewer_permissions: Page.viewable_pages(current_user))
  end

  def update_primary_email(primary_email)
    return unless primary_email.present?

    # First, ensure the current primary email is marked as not primary if it's not the same as the new one
    @teacher.email_addresses.find_by(primary: true)&.update(primary: false)

    primary_email_record = @teacher.email_addresses.find_or_initialize_by(email: primary_email)
    primary_email_record.primary = true

    primary_email_record.save if primary_email_record.changed?
  end
end
